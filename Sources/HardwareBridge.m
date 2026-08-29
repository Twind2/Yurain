#import "HardwareBridge.h"
#import <IOKit/IOKitLib.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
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
            NSNumber *location = PPKProperty(service, CFSTR("locationID"));
            NSNumber *physicalPort = location ? @((location.unsignedIntValue >> 20) & 0xF) : @0;
            NSNumber *speed = PPKProperty(service, CFSTR("USBSpeed"));
            id current = PPKProperty(service, CFSTR("kUSBCurrentAvailable")) ?: PPKProperty(service, CFSTR("USB Bus Power Available")) ?: @"未公开";
            io_string_t buffer = {0};
            NSString *path = IORegistryEntryGetPath(service, kIOServicePlane, buffer) == KERN_SUCCESS ? [NSString stringWithUTF8String:buffer] : @"未公开";
            // VID/PID is not unique: two identical devices previously produced the
            // same key and could crash Swift's Dictionary(uniqueKeysWithValues:).
            NSString *identity = serial.length ? [NSString stringWithFormat:@"%@:%@:%@", vendor, product, serial]
                                                : [NSString stringWithFormat:@"%@:%@:%@", vendor, product,
                                                   location ?: path];
            NSString *detail = [NSString stringWithFormat:@"%@ (%04X:%04X)", name, vendor.unsignedIntValue, product.unsignedIntValue];
            [result addObject:@{@"name":name, @"identity":identity, @"detail":detail, @"vendor":vendor, @"product":product,
                                @"serial":serial, @"location":location ? [NSString stringWithFormat:@"0x%08X", location.unsignedIntValue] : @"未公开",
                                @"physicalPort":physicalPort,
                                @"speed":speed ?: @0, @"speedText":PPKSpeedText(speed), @"current":current, @"path":path}];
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
    NSString *power = epr && currentCode == 2 ? @"最高 240 W（EPR 50 V / 5 A）" :
                      (currentCode == 2 ? @"最高 100 W（SPR 20 V / 5 A）" : @"最高 60 W（20 V / 3 A）");
    return @{@"current":current, @"speed":speed, @"power":power, @"epr":@(epr),
             @"hw":@((vdo >> 28) & 0xF), @"fw":@((vdo >> 24) & 0xF),
             @"vdoVersion":@((vdo >> 21) & 0x7), @"reserved":@(((vdo >> 20) & 1) || currentCode == 0 || currentCode == 3 || speedCode > 4)};
}

NSArray<NSDictionary *> *PPKPortSnapshots(void) {
    NSMutableDictionary<NSString *, NSMutableDictionary *> *ports = [NSMutableDictionary dictionary];
    NSMutableDictionary *magSafe = [@{@"kind":@"magsafe", @"portNumber":@0, @"title":@"MagSafe",
                                      @"connected":@NO, @"dataActive":@NO, @"role":@"disconnected", @"orientation":@"—",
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
                BOOL connected = [p[@"ConnectionActive"] boolValue] || [p[@"IOAccessoryDetect"] boolValue];
                magSafe[@"connected"] = @(connected);
                magSafe[@"role"] = connected ? @"connected" : @"disconnected";
                magSafe[@"overcurrent"] = p[@"Overcurrent Count"] ?: @0;
            }
            // Type11 is MagSafe 3 on this machine. Only PortType 2 is USB-C;
            // treating every HPM interface as USB-C created the phantom C3.
            if (number && [p[@"PortType"] integerValue] == 2) {
                io_string_t pathBuffer = {0};
                NSString *registryPath = IORegistryEntryGetPath(service, kIOServicePlane, pathBuffer) == KERN_SUCCESS ? [NSString stringWithUTF8String:pathBuffer] : @"";
                // WhatCable's physical key convention: raw PortType/PortNumber.
                // Multiple IOKit controller classes can describe the same port;
                // this key merges them instead of creating duplicate C cards.
                NSString *stableKey = [NSString stringWithFormat:@"2/%@", number];
                NSArray *active = p[@"TransportsActive"] ?: @[];
                NSNumber *orientation = p[@"PlugOrientation"] ?: @0;
                BOOL data = [active containsObject:@"USB2"] || [active containsObject:@"USB3"] || [active containsObject:@"CIO"];
                NSDictionary *powerSourceNode = PPKFindDescendant(service, @"IOPortFeaturePowerSource", 0);
                // The HPM port's own transport subtree is the authoritative
                // physical association. locationID bit slicing is controller-
                // dependent and moved devices between C1/C2 after re-enumeration.
                NSDictionary *usbTransport = PPKFindDescendant(service, @"IOPortTransportStateUSB3", 0);
                if (![usbTransport[@"Active"] boolValue]) usbTransport = PPKFindDescendant(service, @"IOPortTransportStateUSB2", 0);
                NSDictionary *usbMeta = [usbTransport[@"Metadata"] isKindOfClass:NSDictionary.class] ? usbTransport[@"Metadata"] : usbTransport;
                NSString *usbName = [usbMeta[@"Product"] isKindOfClass:NSString.class] ? usbMeta[@"Product"] : @"";
                NSString *usbSerial = [usbMeta[@"Serial Number"] isKindOfClass:NSString.class] ? usbMeta[@"Serial Number"] : @"";
                NSNumber *usbVendor = usbMeta[@"Vendor ID"], *usbProduct = usbMeta[@"Product ID"];
                NSString *usbIdentity = @"";
                if (usbVendor && usbProduct && usbSerial.length) usbIdentity = [NSString stringWithFormat:@"%@:%@:%@", usbVendor, usbProduct, usbSerial];
                // Without a serial, remember the model rather than the port so
                // the same device can trigger guard after moving to C1/C2.
                else if (usbVendor && usbProduct && usbName.length) usbIdentity = [NSString stringWithFormat:@"%@:%@:name:%@", usbVendor, usbProduct, usbName.lowercaseString];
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
                    decoded[@"vdoVersion"], decoded[@"hw"], decoded[@"fw"], [decoded[@"reserved"] boolValue] ? @"发现保留位/字段异常，仅作参考" : @"未发现基本字段异常"];
                if (vdos.count) { [cableDetails appendString:@"Discover Identity VDO：\n"]; for (NSUInteger i=0;i<vdos.count;i++) [cableDetails appendFormat:@"  VDO %lu：%@\n", (unsigned long)i+1, PPKHexData(vdos[i])]; }
                else [cableDetails appendString:@"Discover Identity：系统未返回（线缆可能无 E‑Marker）\n"];
                [cableDetails appendFormat:@"\n活动协议：%@\n插头方向：%@\n过流计数：%@\n连接计数：%@\n",
                    [active componentsJoinedByString:@" + "], orientation.integerValue == 1 ? @"CC1" : (orientation.integerValue == 2 ? @"CC2" : @"未知"), p[@"Overcurrent Count"] ?: @0, p[@"ConnectionCount"] ?: @0];
                ports[stableKey] = [@{@"kind":@"usb-c", @"portNumber":number, @"stableKey":stableKey,
                                   @"title":@"USB‑C",
                                   @"connected":@([active containsObject:@"CC"]),
                                   @"dataActive":@(data), @"powerSourcePresent":@(powerSourceNode != nil), @"role":data ? @"external" : @"unknown",
                                   @"orientation":orientation.integerValue == 1 ? @"正向（CC1）" : (orientation.integerValue == 2 ? @"反向（CC2）" : @"未知"),
                                   @"protocols":[active componentsJoinedByString:@" + "],
                                   @"overcurrent":p[@"Overcurrent Count"] ?: @0,
                                   @"actualVoltageV":@0, @"actualCurrentA":@0, @"actualPowerW":@0,
                                   @"configuredVoltageV":@0, @"configuredCurrentA":@0,
                                   @"cableSummary": cableSummary, @"cableDetails":cableDetails,
                                   @"deviceName":usbName, @"deviceIdentity":usbIdentity,
                                   @"deviceVendor":usbVendor ?: @0, @"deviceProduct":usbProduct ?: @0, @"deviceSerial":usbSerial,
                                   @"speedText":usbTransport[@"DataRateDescription"] ?: @""} mutableCopy];
            }
            IOObjectRelease(service);
        }
        IOObjectRelease(iterator);
      }
    }

    NSArray<NSString *> *stableKeys = [[ports allKeys] sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
    NSMutableDictionary<NSNumber *, NSMutableDictionary *> *portsByNumber = [NSMutableDictionary dictionary];
    [stableKeys enumerateObjectsUsingBlock:^(NSString *key, NSUInteger index, BOOL *stop) {
        NSMutableDictionary *port = ports[key];
        port[@"displayIndex"] = @(index + 1);
        port[@"title"] = [NSString stringWithFormat:@"C%lu · 物理端口 %@", (unsigned long)index + 1, port[@"portNumber"]];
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
                ![outputPorts containsObject:port[@"portNumber"]] && ![port[@"dataActive"] boolValue]) [inputCandidates addObject:port];
        }
        // A physically connected MagSafe always wins. Do not let a transient CC
        // state on USB-C steal system input telemetry during hot-plug.
        NSMutableDictionary *input = [magSafe[@"connected"] boolValue] ? magSafe : inputCandidates.firstObject;
        if (input) {
            input[@"connected"] = @YES; input[@"role"] = @"power-input";
            input[@"adapterRatedW"] = adapter[@"Watts"] ?: @0;
            input[@"configuredVoltageV"] = @([adapter[@"AdapterVoltage"] doubleValue] / 1000.0);
            input[@"configuredCurrentA"] = @([adapter[@"Current"] doubleValue] / 1000.0);
            input[@"actualVoltageV"] = @([telemetry[@"SystemVoltageIn"] doubleValue] / 1000.0);
            input[@"actualCurrentA"] = @([telemetry[@"SystemCurrentIn"] doubleValue] / 1000.0);
            input[@"actualPowerW"] = @([telemetry[@"SystemPowerIn"] doubleValue] / 1000.0);
            input[@"adapterDescription"] = adapter[@"Description"] ?: @"充电器";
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

    NSArray *devices = PPKScanUSBDevices();
    for (NSDictionary *device in devices) {
        NSNumber *number = device[@"physicalPort"];
        NSMutableDictionary *port = portsByNumber[number];
        if (!port || number.integerValue == 0) continue;
        // Only use the legacy locationID fallback when the authoritative HPM
        // transport subtree did not identify a device for this port.
        if ([port[@"deviceIdentity"] length] || [port[@"deviceName"] length]) continue;
        port[@"deviceName"] = device[@"name"] ?: @"USB 设备";
        port[@"speedText"] = device[@"speedText"] ?: @"未公开";
        port[@"deviceIdentity"] = device[@"identity"] ?: @"";
        port[@"deviceVendor"] = device[@"vendor"] ?: @0;
        port[@"deviceProduct"] = device[@"product"] ?: @0;
        port[@"deviceSerial"] = device[@"serial"] ?: @"";
        port[@"role"] = @"external"; port[@"connected"] = @YES;
    }

    NSMutableArray *result = [NSMutableArray array];
    for (NSString *key in stableKeys) [result addObject:ports[key]];
    [result addObject:magSafe];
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
    _assertionID = 0; _active = NO; return YES;
}
- (void)dealloc { [self setActive:NO error:nil]; }
@end
