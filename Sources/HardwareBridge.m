#import "HardwareBridge.h"
#import <IOKit/IOKitLib.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <IOKit/pwr_mgt/IOPM.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>

static id PPKProperty(io_registry_entry_t service, CFStringRef key) {
    return CFBridgingRelease(IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0));
}

static NSString *PPKSpeedText(NSNumber *speed) {
    switch (speed.integerValue) {
        case 1: return @"USB Low Speed (1.5 Mbps)";
        case 2: return @"USB Full Speed (12 Mbps)";
        case 3: return @"USB 2 High Speed (480 Mbps)";
        case 4: return @"USB 3 SuperSpeed (5 Gbps)";
        case 5: return @"USB 3 SuperSpeed+ (10/20 Gbps，系统未细分)";
        default: return speed ? [NSString stringWithFormat:@"系统速度代码 %@", speed] : @"未公开";
    }
}

static NSString *PPKNormalized(NSString *value) {
    if (![value isKindOfClass:NSString.class]) return @"";
    return [[value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString];
}

static NSString *PPKDeviceFingerprint(NSNumber *vendor, NSNumber *product, NSString *serial, NSString *name) {
    if (!vendor || !product) return @"";
    NSString *serialKey = PPKNormalized(serial);
    if (serialKey.length) return [NSString stringWithFormat:@"%04X:%04X:serial:%@", vendor.unsignedIntValue, product.unsignedIntValue, serialKey];
    NSString *nameKey = PPKNormalized(name);
    return nameKey.length ? [NSString stringWithFormat:@"%04X:%04X:name:%@", vendor.unsignedIntValue, product.unsignedIntValue, nameKey] : @"";
}

static NSString *PPKInstanceIdentity(NSNumber *vendor, NSNumber *product, NSString *serial, NSString *path) {
    // Hardware serials are not trustworthy unique keys. The registry path makes
    // this an identity for one physical attachment instance and prevents a
    // duplicate serial from becoming a duplicate Swift Dictionary key.
    return [NSString stringWithFormat:@"%04X:%04X:%@:%@", vendor.unsignedIntValue, product.unsignedIntValue,
            PPKNormalized(serial).length ? PPKNormalized(serial) : @"no-serial", path.length ? path : @"unknown-path"];
}

NSArray<NSDictionary *> *PPKScanUSBDevices(void) {
    io_iterator_t iterator = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator) != KERN_SUCCESS) return @[];
    NSMutableArray *result = [NSMutableArray array];
    io_registry_entry_t service;
    while ((service = IOIteratorNext(iterator))) {
        NSNumber *vendor = PPKProperty(service, CFSTR("idVendor"));
        NSNumber *product = PPKProperty(service, CFSTR("idProduct"));
        if (vendor && product) {
            NSString *name = PPKProperty(service, CFSTR("USB Product Name"));
            if (![name isKindOfClass:NSString.class]) name = @"USB Device";
            NSString *serial = PPKProperty(service, CFSTR("USB Serial Number"));
            if (![serial isKindOfClass:NSString.class]) serial = @"";
            NSString *containerID = PPKProperty(service, CFSTR("kUSBContainerID"));
            if (![containerID isKindOfClass:NSString.class]) containerID = @"";
            NSNumber *location = PPKProperty(service, CFSTR("locationID"));
            NSNumber *physicalPort = location ? @((location.unsignedIntValue >> 20) & 0xF) : @0;
            NSNumber *speed = PPKProperty(service, CFSTR("USBSpeed"));
            io_string_t buffer = {0};
            NSString *path = IORegistryEntryGetPath(service, kIOServicePlane, buffer) == KERN_SUCCESS ? [NSString stringWithUTF8String:buffer] : @"未公开";
            NSString *identity = PPKInstanceIdentity(vendor, product, serial, path);
            NSString *persistentIdentity = PPKDeviceFingerprint(vendor, product, serial, name);
            NSString *detail = [NSString stringWithFormat:@"%@ (%04X:%04X)", name, vendor.unsignedIntValue, product.unsignedIntValue];
            [result addObject:@{@"name":name, @"identity":identity,
                                @"persistentIdentity":persistentIdentity, @"fingerprint":persistentIdentity,
                                @"containerID":PPKNormalized(containerID),
                                @"detail":detail, @"vendor":vendor, @"product":product,
                                @"serial":serial, @"location":location ?: @0, @"path":path,
                                @"physicalPort":physicalPort,
                                @"speedText":PPKSpeedText(speed)}];
        }
        IOObjectRelease(service);
    }
    IOObjectRelease(iterator);
    [result sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [a[@"detail"] localizedStandardCompare:b[@"detail"]]; }];
    return result;
}

static NSDictionary *PPKServiceProperties(const char *className) {
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(className));
    if (!service) return @{};
    CFMutableDictionaryRef raw = NULL;
    IORegistryEntryCreateCFProperties(service, &raw, kCFAllocatorDefault, 0);
    IOObjectRelease(service);
    return raw ? CFBridgingRelease(raw) : @{};
}

static NSDictionary *PPKFindDescendant(io_registry_entry_t parent, NSString *className, NSUInteger depth) {
    if (depth > 6) return nil;
    io_iterator_t children = 0;
    if (IORegistryEntryGetChildIterator(parent, kIOServicePlane, &children) != KERN_SUCCESS) return nil;
    io_registry_entry_t child; NSDictionary *found = nil;
    while (!found && (child = IOIteratorNext(children))) {
        io_name_t classBuffer = {0}; IOObjectGetClass(child, classBuffer);
        if ([className isEqualToString:[NSString stringWithUTF8String:classBuffer]]) {
            CFMutableDictionaryRef raw = NULL; IORegistryEntryCreateCFProperties(child, &raw, kCFAllocatorDefault, 0);
            found = raw ? CFBridgingRelease(raw) : @{};
        } else found = PPKFindDescendant(child, className, depth + 1);
        IOObjectRelease(child);
    }
    IOObjectRelease(children); return found;
}

static NSString *PPKHexData(id value) {
    if (![value isKindOfClass:NSData.class]) return [value description] ?: @"—";
    const unsigned char *bytes = [value bytes]; NSMutableString *out = [NSMutableString stringWithString:@"0x"];
    for (NSUInteger i = 0; i < [value length]; i++) [out appendFormat:@"%02X", bytes[i]];
    return out;
}

static uint32_t PPKVDO(id value) {
    if (![value isKindOfClass:NSData.class] || [value length] < 4) return 0;
    const unsigned char *b = [value bytes];
    return (uint32_t)b[0] | ((uint32_t)b[1] << 8) | ((uint32_t)b[2] << 16) | ((uint32_t)b[3] << 24);
}

static NSDictionary *PPKDecodePassiveCableVDO(uint32_t vdo) {
    unsigned currentCode = (vdo >> 5) & 0x3, speedCode = vdo & 0x7;
    NSString *current = currentCode == 1 ? @"3 A" : (currentCode == 2 ? @"5 A" : @"保留/异常值");
    NSArray *speeds = @[@"USB 2.0（无 SuperSpeed）", @"USB 3.2 Gen 1（5 Gbps）",
        @"USB 3.2 / USB4 Gen 2（20 Gbps）", @"USB4 Gen 3（40 Gbps）", @"USB4 Gen 4（80 Gbps）"];
    NSString *speed = speedCode < speeds.count ? speeds[speedCode] : @"保留/异常速度值";
    BOOL epr = ((vdo >> 17) & 1) != 0;
    NSString *power = epr && currentCode == 2 ? @"最高支持 USB PD EPR 240 W（48 V / 5 A；线缆 VBUS 等级 50 V）" :
                      (currentCode == 2 ? @"最高 100 W（SPR 20 V / 5 A）" : @"最高 60 W（20 V / 3 A）");
    return @{@"current":current, @"speed":speed, @"power":power, @"epr":@(epr),
             @"hw":@((vdo >> 28) & 0xF), @"fw":@((vdo >> 24) & 0xF),
             @"vdoVersion":@((vdo >> 21) & 0x7), @"reserved":@(((vdo >> 20) & 1) || currentCode == 0 || currentCode == 3 || speedCode > 4)};
}

static id PPKFindValueForKey(id object, NSString *wantedKey, NSUInteger depth) {
    if (depth > 8) return nil;
    if ([object isKindOfClass:NSDictionary.class]) {
        id direct = object[wantedKey];
        if (direct) return direct;
        for (id value in [object allValues]) {
            id found = PPKFindValueForKey(value, wantedKey, depth + 1);
            if (found) return found;
        }
    } else if ([object isKindOfClass:NSArray.class]) {
        for (id value in object) {
            id found = PPKFindValueForKey(value, wantedKey, depth + 1);
            if (found) return found;
        }
    }
    return nil;
}

static double PPKPowerOptionWatts(id object) {
    if (![object isKindOfClass:NSDictionary.class]) return 0;
    // Current IOPortFeaturePowerSource dictionaries use the explicit unit
    // suffixes below (for example, "Max Power (mW)"). Keep the older keys as
    // fallbacks because they were used by earlier macOS releases.
    double milliWatts = [PPKFindValueForKey(object, @"Max Power (mW)", 0) doubleValue];
    if (milliWatts > 0) return milliWatts / 1000.0;

    double watts = [PPKFindValueForKey(object, @"Watts", 0) doubleValue];
    if (watts > 1000) watts /= 1000.0;
    if (watts > 0) return watts;

    double mv = [PPKFindValueForKey(object, @"Voltage (mV)", 0) doubleValue];
    if (mv <= 0) mv = [PPKFindValueForKey(object, @"Voltage", 0) doubleValue];
    if (mv <= 0) mv = [PPKFindValueForKey(object, @"AdapterVoltage", 0) doubleValue];

    double ma = [PPKFindValueForKey(object, @"Max Current (mA)", 0) doubleValue];
    if (ma <= 0) ma = [PPKFindValueForKey(object, @"Current (mA)", 0) doubleValue];
    if (ma <= 0) ma = [PPKFindValueForKey(object, @"Current", 0) doubleValue];
    if (mv > 1000) mv /= 1000.0;
    if (ma > 100) ma /= 1000.0;
    return mv * ma;
}

static id PPKWinningPowerOption(NSDictionary *powerSourceNode) {
    id winning = PPKFindValueForKey(powerSourceNode, @"WinningPowerSourceOption", 0);
    if ([winning isKindOfClass:NSDictionary.class]) return winning;
    NSArray *options = PPKFindValueForKey(powerSourceNode, @"PowerSourceOptions", 0);
    if (![options isKindOfClass:NSArray.class]) options = PPKFindValueForKey(powerSourceNode, @"Power Source Options", 0);
    if ([winning respondsToSelector:@selector(integerValue)] && [options isKindOfClass:NSArray.class]) {
        NSInteger index = [winning integerValue];
        if (index >= 0 && index < (NSInteger)options.count) return options[index];
        if (index > 0 && index <= (NSInteger)options.count) return options[index - 1];
    }
    return winning;
}

static void PPKMergePort(NSMutableDictionary *target, NSDictionary *source) {
    if (!target) return;
    BOOL sourceConnected = [source[@"connected"] boolValue];
    target[@"connected"] = @([target[@"connected"] boolValue] || sourceConnected);
    for (NSString *flag in @[@"hasUSBData", @"hasThunderbolt", @"hasDisplayPort", @"isPowerSink", @"isPowerSource", @"powerSourcePresent"]) {
        target[flag] = @([target[flag] boolValue] || [source[flag] boolValue]);
    }
    NSMutableOrderedSet *protocols = [NSMutableOrderedSet orderedSet];
    for (NSString *text in @[target[@"protocols"] ?: @"", source[@"protocols"] ?: @""]) {
        for (NSString *part in [text componentsSeparatedByString:@" + "]) if (part.length) [protocols addObject:part];
    }
    target[@"protocols"] = [[protocols array] componentsJoinedByString:@" + "];
    if ([source[@"powerEvidenceW"] doubleValue] > [target[@"powerEvidenceW"] doubleValue]) target[@"powerEvidenceW"] = source[@"powerEvidenceW"];
    // Prefer live, richer evidence; never let an inactive duplicate controller
    // erase marker/device information from an active node.
    NSArray *richFields = @[@"orientation", @"cableSummary", @"cableDetails", @"deviceName",
                            @"devicePersistentIdentity", @"deviceFingerprint", @"deviceVendor", @"deviceProduct",
                            @"deviceSerial", @"speedText", @"overcurrent"];
    for (NSString *key in richFields) {
        id value = source[key];
        BOOL meaningful = value && !([value isKindOfClass:NSString.class] && [value length] == 0);
        if (meaningful && (sourceConnected || !target[key])) target[key] = value;
    }
}

NSArray<NSDictionary *> *PPKPortSnapshotsWithDevices(NSArray<NSDictionary *> *devices) {
    NSMutableDictionary<NSString *, NSMutableDictionary *> *ports = [NSMutableDictionary dictionary];
    BOOL hasMagSafe = NO;
    NSMutableDictionary *magSafe = [@{@"kind":@"magsafe", @"portNumber":@0,
                                      @"connected":@NO, @"role":@"disconnected", @"orientation":@"—",
                                      @"protocols":@"电源", @"overcurrent":@0, @"actualVoltageV":@0,
                                      @"actualCurrentA":@0, @"actualPowerW":@0, @"configuredVoltageV":@0,
                                      @"configuredCurrentA":@0, @"adapterRatedW":@0} mutableCopy];
    NSArray<NSString *> *controllerClasses = @[@"AppleHPMInterfaceType10", @"AppleHPMInterfaceType11",
        @"AppleHPMInterfaceType12", @"AppleHPMInterfaceType18", @"AppleTCControllerType10", @"AppleTCControllerType11"];
    NSMutableSet<NSNumber *> *seenEntries = [NSMutableSet set];
    for (NSString *controllerClass in controllerClasses) {
      io_iterator_t iterator = 0;
      if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(controllerClass.UTF8String), &iterator) == KERN_SUCCESS) {
        io_service_t service;
        while ((service = IOIteratorNext(iterator))) {
            uint64_t entryID = 0; IORegistryEntryGetRegistryEntryID(service, &entryID);
            if ([seenEntries containsObject:@(entryID)]) { IOObjectRelease(service); continue; }
            [seenEntries addObject:@(entryID)];
            CFMutableDictionaryRef raw = NULL;
            IORegistryEntryCreateCFProperties(service, &raw, kCFAllocatorDefault, 0);
            NSDictionary *p = raw ? CFBridgingRelease(raw) : @{};
            NSNumber *number = p[@"PortNumber"];
            if ([p[@"PortType"] integerValue] == 17) {
                hasMagSafe = YES;
                BOOL connected = [p[@"ConnectionActive"] boolValue] || [p[@"IOAccessoryDetect"] boolValue];
                magSafe[@"connected"] = @(connected);
                magSafe[@"role"] = connected ? @"connected" : @"disconnected";
                magSafe[@"overcurrent"] = p[@"Overcurrent Count"] ?: @0;
            }
            // Type11 is MagSafe 3 on this machine. Only PortType 2 is USB-C;
            // treating every HPM interface as USB-C created the phantom C3.
            if (number && [p[@"PortType"] integerValue] == 2) {
                // WhatCable's physical key convention: raw PortType/PortNumber.
                // Multiple IOKit controller classes can describe the same port;
                // this key merges them instead of creating duplicate C cards.
                NSString *stableKey = [NSString stringWithFormat:@"2/%@", number];
                NSArray *active = p[@"TransportsActive"] ?: @[];
                NSNumber *orientation = p[@"PlugOrientation"] ?: @0;
                BOOL hasUSBData = [active containsObject:@"USB2"] || [active containsObject:@"USB3"];
                BOOL hasThunderbolt = [active containsObject:@"CIO"] || [active containsObject:@"Thunderbolt"];
                BOOL hasDisplayPort = [active containsObject:@"DP"] || [active containsObject:@"DisplayPort"];
                NSDictionary *powerSourceNode = PPKFindDescendant(service, @"IOPortFeaturePowerSource", 0);
                id winningOption = PPKWinningPowerOption(powerSourceNode);
                // Only a selected option is strong enough to attribute global
                // system telemetry. Advertised PDO capability alone does not
                // prove that this port won when several supplies are attached.
                double powerEvidenceW = PPKPowerOptionWatts(winningOption);
                BOOL isPowerSink = powerSourceNode != nil || winningOption != nil || [PPKFindValueForKey(powerSourceNode, @"IsSink", 0) boolValue] ||
                                   [PPKFindValueForKey(powerSourceNode, @"PowerSink", 0) boolValue];
                // The HPM port's own transport subtree is the authoritative
                // physical association. locationID bit slicing is controller-
                // dependent and moved devices between C1/C2 after re-enumeration.
                NSDictionary *usbTransport = PPKFindDescendant(service, @"IOPortTransportStateUSB3", 0);
                if (![usbTransport[@"Active"] boolValue]) usbTransport = PPKFindDescendant(service, @"IOPortTransportStateUSB2", 0);
                NSDictionary *usbMeta = [usbTransport[@"Metadata"] isKindOfClass:NSDictionary.class] ? usbTransport[@"Metadata"] : usbTransport;
                NSString *usbName = [usbMeta[@"Product"] isKindOfClass:NSString.class] ? usbMeta[@"Product"] : @"";
                NSString *usbSerial = [usbMeta[@"Serial Number"] isKindOfClass:NSString.class] ? usbMeta[@"Serial Number"] : @"";
                NSNumber *usbVendor = usbMeta[@"Vendor ID"], *usbProduct = usbMeta[@"Product ID"];
                NSString *usbPersistentIdentity = PPKDeviceFingerprint(usbVendor, usbProduct, usbSerial, usbName);
                NSDictionary *marker = PPKFindDescendant(service, @"IOPortTransportComponentCCUSBPDSOPp", 0);
                NSDictionary *meta = [marker[@"Metadata"] isKindOfClass:NSDictionary.class] ? marker[@"Metadata"] : marker;
                NSString *cableSummary = marker ? [NSString stringWithFormat:@"%@ · VID 0x%04X · PID 0x%04X",
                    meta[@"Product Type Description"] ?: @"E‑Marker 线缆", [meta[@"Vendor ID"] unsignedIntValue], [meta[@"Product ID"] unsignedIntValue]] : @"未检测到 E‑Marker（常见于 3A/60W 以下线缆）";
                NSMutableString *cableDetails = [NSMutableString stringWithFormat:@"E‑Marker / SOP′\n类型：%@\nVendor ID：0x%04X\nProduct ID：0x%04X\nbcdDevice：%@\nPD 规范版本：%@\n",
                    meta[@"Product Type Description"] ?: @"未公开", [meta[@"Vendor ID"] unsignedIntValue], [meta[@"Product ID"] unsignedIntValue], meta[@"bcdDevice"] ?: @"—", marker[@"Specification Revision"] ?: @"—"];
                NSString *markerMaker = meta[@"Manufacturer"] ?: meta[@"Manufacturer Name"] ?: meta[@"Vendor Name"];
                if ([markerMaker isKindOfClass:NSString.class] && markerMaker.length) [cableDetails appendFormat:@"制造商：%@\n", markerMaker];
                NSArray *vdos = meta[@"VDOs"];
                NSDictionary *decoded = vdos.count >= 4 && [meta[@"Product Type"] integerValue] == 3 ? PPKDecodePassiveCableVDO(PPKVDO(vdos[3])) : nil;
                if (decoded) cableSummary = [NSString stringWithFormat:@"%@ · %@ · %@", decoded[@"power"], decoded[@"current"], decoded[@"speed"]];
                if (vdos.count >= 2) [cableDetails appendFormat:@"USB‑IF 认证状态 XID：0x%08X（仅表示线缆声明值）\n", PPKVDO(vdos[1])];
                if (decoded) [cableDetails appendFormat:@"额定电流：%@\n额定功率：%@\n数据能力：%@\nEPR：%@\nCable VDO 版本：%@ · HW %@ · FW %@\n一致性检查：%@\n",
                    decoded[@"current"], decoded[@"power"], decoded[@"speed"], [decoded[@"epr"] boolValue] ? @"支持" : @"不支持",
                    decoded[@"vdoVersion"], decoded[@"hw"], decoded[@"fw"], [decoded[@"reserved"] boolValue] ? @"发现已检查字段异常，仅作参考" : @"已检查字段未见异常（未完整验证全部保留位与连接器字段）"];
                if (vdos.count) { [cableDetails appendString:@"Discover Identity VDO：\n"]; for (NSUInteger i=0;i<vdos.count;i++) [cableDetails appendFormat:@"  VDO %lu：%@\n", (unsigned long)i+1, PPKHexData(vdos[i])]; }
                else [cableDetails appendString:@"Discover Identity：系统未返回（线缆可能无 E‑Marker）\n"];
                [cableDetails appendFormat:@"\n活动协议：%@\n插头方向：%@\n过流计数：%@\n连接计数：%@\n",
                    [active componentsJoinedByString:@" + "], orientation.integerValue == 1 ? @"CC1" : (orientation.integerValue == 2 ? @"CC2" : @"未知"), p[@"Overcurrent Count"] ?: @0, p[@"ConnectionCount"] ?: @0];
                BOOL connected = [active containsObject:@"CC"];
                NSMutableDictionary *newPort = [@{@"kind":@"usb-c", @"portNumber":number,
                                   @"connected":@(connected), @"hasUSBData":@(hasUSBData),
                                   @"hasThunderbolt":@(hasThunderbolt), @"hasDisplayPort":@(hasDisplayPort),
                                   @"isPowerSink":@(isPowerSink), @"isPowerSource":@NO,
                                   @"powerSourcePresent":@(powerSourceNode != nil), @"powerEvidenceW":@(powerEvidenceW),
                                   @"role":(hasUSBData || hasThunderbolt || hasDisplayPort) ? @"external" : @"unknown",
                                   @"orientation":orientation.integerValue == 1 ? @"正向（CC1）" : (orientation.integerValue == 2 ? @"反向（CC2）" : @"未知"),
                                   @"protocols":[active componentsJoinedByString:@" + "],
                                   @"overcurrent":p[@"Overcurrent Count"] ?: @0,
                                   @"actualVoltageV":@0, @"actualCurrentA":@0, @"actualPowerW":@0,
                                   @"configuredVoltageV":@0, @"configuredCurrentA":@0,
                                   @"cableSummary": cableSummary, @"cableDetails":cableDetails,
                                   @"deviceName":usbName,
                                   @"devicePersistentIdentity":usbPersistentIdentity, @"deviceFingerprint":usbPersistentIdentity,
                                   @"deviceVendor":usbVendor ?: @0, @"deviceProduct":usbProduct ?: @0, @"deviceSerial":usbSerial,
                                   @"speedText":usbTransport[@"DataRateDescription"] ?: @""} mutableCopy];
                if (!connected) {
                    newPort[@"cableSummary"] = @"端口未连接";
                    newPort[@"cableDetails"] = @"端口未连接，暂无线缆数据。";
                    for (NSString *field in @[@"deviceName", @"devicePersistentIdentity", @"deviceFingerprint", @"deviceSerial", @"speedText"]) newPort[field] = @"";
                    newPort[@"deviceVendor"] = @0; newPort[@"deviceProduct"] = @0;
                }
                if (ports[stableKey]) PPKMergePort(ports[stableKey], newPort);
                else ports[stableKey] = newPort;
            }
            IOObjectRelease(service);
        }
        IOObjectRelease(iterator);
      }
    }

    NSArray<NSString *> *stableKeys = [[ports allKeys] sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
    NSMutableDictionary<NSNumber *, NSMutableDictionary *> *portsByNumber = [NSMutableDictionary dictionary];
    [stableKeys enumerateObjectsUsingBlock:^(NSString *key, NSUInteger index, BOOL *stop) {
        (void)stop;
        NSMutableDictionary *port = ports[key];
        port[@"displayIndex"] = @(index + 1);
        if (![port[@"connected"] boolValue]) {
            port[@"cableSummary"] = @"端口未连接";
            port[@"cableDetails"] = @"端口未连接，暂无线缆数据。";
            for (NSString *field in @[@"deviceName", @"devicePersistentIdentity", @"deviceFingerprint", @"deviceSerial", @"speedText"]) port[field] = @"";
            port[@"deviceVendor"] = @0; port[@"deviceProduct"] = @0;
        }
        if (!portsByNumber[port[@"portNumber"]]) portsByNumber[port[@"portNumber"]] = port;
    }];

    NSDictionary *battery = PPKServiceProperties("AppleSmartBattery");
    NSArray *powerOut = battery[@"PowerOutDetails"] ?: @[];
    NSMutableSet *outputPorts = [NSMutableSet set];
    for (NSDictionary *out in powerOut) {
        NSNumber *number = out[@"PortIndex"];
        NSMutableDictionary *port = portsByNumber[number];
        if (!port) continue;
        double mw = [out[@"Watts"] doubleValue];
        double mv = [out[@"AdapterVoltage"] doubleValue];
        double ma = [out[@"Current"] doubleValue];
        if (mw <= 0 && ma <= 0) continue;
        [outputPorts addObject:number];
        port[@"isPowerSource"] = @YES; port[@"isPowerSink"] = @NO;
        port[@"role"] = @"external";
        port[@"actualVoltageV"] = @(mv / 1000.0);
        port[@"actualCurrentA"] = @(ma / 1000.0);
        port[@"actualPowerW"] = @(mw / 1000.0);
        port[@"configuredVoltageV"] = @([out[@"ConfiguredVoltage"] doubleValue] / 1000.0);
        port[@"configuredCurrentA"] = @([out[@"ConfiguredCurrent"] doubleValue] / 1000.0);
    }

    BOOL externalPower = [battery[@"ExternalConnected"] boolValue];
    NSDictionary *adapter = battery[@"AdapterDetails"] ?: @{};
    NSDictionary *telemetry = battery[@"PowerTelemetryData"] ?: @{};
    if (externalPower) {
        NSMutableArray<NSMutableDictionary *> *inputCandidates = [NSMutableArray array];
        for (NSString *key in ports) {
            NSMutableDictionary *port = ports[key];
            if ([port[@"connected"] boolValue] && [port[@"powerSourcePresent"] boolValue] &&
                ![outputPorts containsObject:port[@"portNumber"]]) [inputCandidates addObject:port];
        }
        if (hasMagSafe && [magSafe[@"connected"] boolValue]) [inputCandidates addObject:magSafe];
        // System telemetry has no port identifier. Attribute it only when there
        // is one candidate or per-port power-source evidence identifies a unique
        // winner. An ambiguous result is safer than putting USB-C watts on MagSafe.
        NSMutableDictionary *input = inputCandidates.count == 1 ? inputCandidates.firstObject : nil;
        if (!input && inputCandidates.count > 1) {
            double best = 0; NSMutableDictionary *bestPort = nil; BOOL tied = NO;
            for (NSMutableDictionary *candidate in inputCandidates) {
                double evidence = [candidate[@"powerEvidenceW"] doubleValue];
                if (evidence > best + 0.5) { best = evidence; bestPort = candidate; tied = NO; }
                else if (evidence > 0 && fabs(evidence - best) <= 0.5) tied = YES;
            }
            if (best > 0 && !tied) input = bestPort;
        }
        if (input) {
            input[@"connected"] = @YES; input[@"role"] = @"power-input"; input[@"isPowerSink"] = @YES;
            input[@"adapterRatedW"] = adapter[@"Watts"] ?: @0;
            input[@"configuredVoltageV"] = @([adapter[@"AdapterVoltage"] doubleValue] / 1000.0);
            input[@"configuredCurrentA"] = @([adapter[@"Current"] doubleValue] / 1000.0);
            input[@"actualVoltageV"] = @([telemetry[@"SystemVoltageIn"] doubleValue] / 1000.0);
            input[@"actualCurrentA"] = @([telemetry[@"SystemCurrentIn"] doubleValue] / 1000.0);
            input[@"actualPowerW"] = @([telemetry[@"SystemPowerIn"] doubleValue] / 1000.0);
            input[@"deviceName"] = adapter[@"Description"] ?: @"电源适配器";
            if ([input[@"kind"] isEqual:@"magsafe"]) {
                input[@"cableSummary"] = @"MagSafe 充电连接";
                input[@"cableDetails"] = [NSString stringWithFormat:@"MagSafe\n充电器：%@\n额定功率：%@ W\n协商电压：%.2f V\n协商电流：%.2f A\n实时输入：%.2f W\n说明：MagSafe 不使用 USB‑C E‑Marker\n",
                    adapter[@"Description"] ?: @"系统未公开", adapter[@"Watts"] ?: @0,
                    [adapter[@"AdapterVoltage"] doubleValue] / 1000.0, [adapter[@"Current"] doubleValue] / 1000.0,
                    [telemetry[@"SystemPowerIn"] doubleValue] / 1000.0];
            }
        }
    }

    NSMutableDictionary<NSString *, NSNumber *> *assignedFingerprints = [NSMutableDictionary dictionary];
    for (NSString *key in stableKeys) {
        NSString *fingerprint = ports[key][@"deviceFingerprint"];
        if (fingerprint.length) assignedFingerprints[fingerprint] = @([assignedFingerprints[fingerprint] integerValue] + 1);
    }
    // A USB 3 hub commonly exposes separate USB2 and USB3 companion devices
    // with different VID/PID/name but the same USB Container ID. If any member
    // is already owned by an HPM port, the whole physical container is owned;
    // never let its companion node occupy another port through locationID.
    NSMutableSet<NSString *> *assignedContainerIDs = [NSMutableSet set];
    for (NSDictionary *device in devices) {
        NSString *fingerprint = device[@"fingerprint"] ?: @"";
        NSString *containerID = device[@"containerID"] ?: @"";
        if (containerID.length && [assignedFingerprints[fingerprint] integerValue] > 0) {
            [assignedContainerIDs addObject:containerID];
        }
    }
    NSMutableDictionary<NSString *, NSNumber *> *consumedFingerprints = [NSMutableDictionary dictionary];
    for (NSDictionary *device in devices) {
        NSString *fingerprint = device[@"fingerprint"] ?: @"";
        NSString *containerID = device[@"containerID"] ?: @"";
        if (containerID.length && [assignedContainerIDs containsObject:containerID]) continue;
        NSInteger consumed = [consumedFingerprints[fingerprint] integerValue];
        if (fingerprint.length && consumed < [assignedFingerprints[fingerprint] integerValue]) {
            consumedFingerprints[fingerprint] = @(consumed + 1);
            continue;
        }
        NSNumber *number = device[@"physicalPort"];
        NSMutableDictionary *port = portsByNumber[number];
        if (!port || number.integerValue == 0) continue;
        // Only use the legacy locationID fallback when the authoritative HPM
        // transport subtree did not identify a device for this port.
        if ([port[@"devicePersistentIdentity"] length] || [port[@"deviceName"] length]) continue;
        port[@"deviceName"] = device[@"name"] ?: @"USB 设备";
        port[@"speedText"] = device[@"speedText"] ?: @"未公开";
        port[@"devicePersistentIdentity"] = device[@"persistentIdentity"] ?: @"";
        port[@"deviceFingerprint"] = fingerprint;
        port[@"deviceVendor"] = device[@"vendor"] ?: @0;
        port[@"deviceProduct"] = device[@"product"] ?: @0;
        port[@"deviceSerial"] = device[@"serial"] ?: @"";
        port[@"hasUSBData"] = @YES; port[@"role"] = @"external"; port[@"connected"] = @YES;
        port[@"cableSummary"] = @"已连接，线缆信息暂不可用";
        port[@"cableDetails"] = @"已检测到 USB 设备，但该端口仅由 locationID 兜底关联，系统未返回可靠的 E‑Marker 信息。";
    }

    NSMutableArray *result = [NSMutableArray array];
    for (NSString *key in stableKeys) [result addObject:ports[key]];
    if (hasMagSafe) [result addObject:magSafe];
    return result;
}

NSDictionary *PPKPowerState(void) {
    CFTypeRef info = IOPSCopyPowerSourcesInfo();
    if (!info) return @{@"ac":@YES};
    CFArrayRef list = IOPSCopyPowerSourcesList(info);
    BOOL ac = YES; NSNumber *percentage = nil;
    for (id source in (__bridge NSArray *)list) {
        CFDictionaryRef raw = IOPSGetPowerSourceDescription(info, (__bridge CFTypeRef)source);
        NSDictionary *d = raw ? (__bridge NSDictionary *)raw : nil;
        NSString *state = d[@kIOPSPowerSourceStateKey]; if (state) ac = [state isEqualToString:@kIOPSACPowerValue];
        NSNumber *current = d[@kIOPSCurrentCapacityKey], *maximum = d[@kIOPSMaxCapacityKey];
        if (maximum.integerValue > 0) percentage = @((NSInteger)llround(100.0 * current.doubleValue / maximum.doubleValue));
    }
    if (list) CFRelease(list); CFRelease(info);
    return percentage ? @{@"ac":@(ac), @"percentage":percentage} : @{@"ac":@(ac)};
}

NSNumber *PPKLidClosed(void) {
    io_service_t rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"));
    if (!rootDomain) return nil;
    id value = PPKProperty(rootDomain, CFSTR("AppleClamshellState"));
    IOObjectRelease(rootDomain);
    return [value isKindOfClass:NSNumber.class] ? value : nil;
}

@implementation PPKLidObserver {
    IONotificationPortRef _port;
    io_service_t _rootDomain;
    io_object_t _notification;
    dispatch_block_t _handler;
}
static void PPKLidChanged(void *context, io_service_t service, uint32_t messageType, void *messageArgument) {
    if (messageType != kIOPMMessageClamshellStateChange) return;
    PPKLidObserver *observer = (__bridge PPKLidObserver *)context;
    [observer performSelector:@selector(handleChange)];
}
- (void)handleChange { if (_handler) _handler(); }
- (instancetype)initWithHandler:(dispatch_block_t)handler {
    if (!(self = [super init])) return nil;
    _handler = [handler copy];
    _rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"));
    if (!_rootDomain) return self;
    _port = IONotificationPortCreate(kIOMainPortDefault);
    if (!_port) return self;
    IONotificationPortSetDispatchQueue(_port, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    IOServiceAddInterestNotification(_port, _rootDomain, kIOGeneralInterest,
                                     PPKLidChanged, (__bridge void *)self, &_notification);
    return self;
}
- (void)dealloc {
    if (_notification) IOObjectRelease(_notification);
    if (_rootDomain) IOObjectRelease(_rootDomain);
    if (_port) IONotificationPortDestroy(_port);
}
@end

@implementation PPKSleepGuard {
    IOPMAssertionID _assertionID;
    BOOL _active;
}
- (BOOL)isActive { return _active; }
- (BOOL)setActive:(BOOL)active error:(NSError **)error {
    if (active == _active) return YES;
    if (active) {
        IOReturn r = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep, kIOPMAssertionLevelOn,
                                                  CFSTR("Yurain: keeping selected USB devices active"), &_assertionID);
        _active = r == kIOReturnSuccess;
        if (!_active && error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:r userInfo:nil];
        return _active;
    }
    if (_assertionID) IOPMAssertionRelease(_assertionID);
    _assertionID = 0; _active = NO;
    return YES;
}
- (void)dealloc { [self setActive:NO error:nil]; }
@end

@implementation PPKUSBObserver {
    IONotificationPortRef _port;
    io_iterator_t _added;
    io_iterator_t _removed;
    dispatch_block_t _handler;
}
static void PPKUSBChanged(void *context, io_iterator_t iterator) {
    io_service_t service;
    while ((service = IOIteratorNext(iterator))) IOObjectRelease(service);
    PPKUSBObserver *observer = (__bridge PPKUSBObserver *)context;
    [observer performSelector:@selector(handleChange)];
}
- (void)handleChange { if (_handler) _handler(); }
- (instancetype)initWithHandler:(dispatch_block_t)handler {
    if (!(self = [super init])) return nil;
    _handler = [handler copy];
    _port = IONotificationPortCreate(kIOMainPortDefault);
    if (!_port) return self;
    IONotificationPortSetDispatchQueue(_port, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    IOServiceAddMatchingNotification(_port, kIOFirstMatchNotification, IOServiceMatching("IOUSBHostDevice"),
                                     PPKUSBChanged, (__bridge void *)self, &_added);
    PPKUSBChanged((__bridge void *)self, _added);
    IOServiceAddMatchingNotification(_port, kIOTerminatedNotification, IOServiceMatching("IOUSBHostDevice"),
                                     PPKUSBChanged, (__bridge void *)self, &_removed);
    PPKUSBChanged((__bridge void *)self, _removed);
    return self;
}
- (void)dealloc {
    if (_added) IOObjectRelease(_added);
    if (_removed) IOObjectRelease(_removed);
    if (_port) IONotificationPortDestroy(_port);
}
@end
