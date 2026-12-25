// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Facet (Sources/Access/StatusBar.m), originally derived from
// leminlimez/Nugget (src/cpp/status_setter.cpp, GPL-3.0).
// Pure C implementation compiled with Clang so bitfield packing matches
// SpringBoard's native arm64 ABI without requiring a bridging header.

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

struct OsmiumStatusBarRawData {
    bool itemIsEnabled[46];
    char timeString[64];
    char shortTimeString[64];
    char dateString[256];
    int GSMSignalStrengthRaw;
    int secondaryGSMSignalStrengthRaw;
    int GSMSignalStrengthBars;
    int secondaryGSMSignalStrengthBars;
    char serviceString[100];
    char secondaryServiceString[100];
    char serviceCrossfadeString[100];
    char secondaryServiceCrossfadeString[100];
    char serviceImages[2][100];
    char operatorDirectory[1024];
    unsigned int serviceContentType;
    unsigned int secondaryServiceContentType;
    unsigned int cellLowDataModeActive : 1;
    unsigned int secondaryCellLowDataModeActive : 1;
    int WiFiSignalStrengthRaw;
    int WiFiSignalStrengthBars;
    unsigned int WiFiLowDataModeActive : 1;
    unsigned int dataNetworkType;
    unsigned int secondaryDataNetworkType;
    int batteryCapacity;
    unsigned int batteryState;
    char batteryDetailString[150];
    int bluetoothBatteryCapacity;
    int thermalColor;
    unsigned int thermalSunlightMode : 1;
    unsigned int slowActivity : 1;
    unsigned int syncActivity : 1;
    char activityDisplayId[256];
    unsigned int bluetoothConnected : 1;
    unsigned int displayRawGSMSignal : 1;
    unsigned int displayRawWiFiSignal : 1;
    unsigned int locationIconType : 1;
    unsigned int voiceControlIconType : 2;
    unsigned int quietModeInactive : 1;
    unsigned int tetheringConnectionCount;
    unsigned int batterySaverModeActive : 1;
    unsigned int deviceIsRTL : 1;
    unsigned int lock : 1;
    char breadcrumbTitle[256];
    char breadcrumbSecondaryTitle[256];
    char personName[100];
    unsigned int electronicTollCollectionAvailable : 1;
    unsigned int radarAvailable : 1;
    unsigned int WiFiLinkWarning : 1;
    unsigned int WiFiSearching : 1;
    double backgroundActivityDisplayStartDate;
    unsigned int shouldShowEmergencyOnlyStatus : 1;
    unsigned int secondaryCellularConfigured : 1;
    char primaryServiceBadgeString[100];
    char secondaryServiceBadgeString[100];
    char quietModeImage[256];
    char quietModeName[256];
    unsigned int extra1 : 1;
};

struct OsmiumStatusBarOverrideData {
    bool overrideItemIsEnabled[46];
    unsigned int overrideTimeString : 1;
    unsigned int overrideDateString : 1;
    unsigned int overrideGSMSignalStrengthRaw : 1;
    unsigned int overrideSecondaryGSMSignalStrengthRaw : 1;
    unsigned int overrideGSMSignalStrengthBars : 1;
    unsigned int overrideSecondaryGSMSignalStrengthBars : 1;
    unsigned int overrideServiceString : 1;
    unsigned int overrideSecondaryServiceString : 1;
    unsigned int overrideServiceImages : 2;
    unsigned int overrideOperatorDirectory : 1;
    unsigned int overrideServiceContentType : 1;
    unsigned int overrideSecondaryServiceContentType : 1;
    unsigned int overrideWiFiSignalStrengthRaw : 1;
    unsigned int overrideWiFiSignalStrengthBars : 1;
    unsigned int overrideDataNetworkType : 1;
    unsigned int overrideSecondaryDataNetworkType : 1;
    unsigned int disallowsCellularDataNetworkTypes : 1;
    unsigned int overrideBatteryCapacity : 1;
    unsigned int overrideBatteryState : 1;
    unsigned int overrideBatteryDetailString : 1;
    unsigned int overrideBluetoothBatteryCapacity : 1;
    unsigned int overrideThermalColor : 1;
    unsigned int overrideSlowActivity : 1;
    unsigned int overrideActivityDisplayId : 1;
    unsigned int overrideBluetoothConnected : 1;
    unsigned int overrideBreadcrumb : 1;
    unsigned int overrideLock;
    unsigned int overrideDisplayRawGSMSignal : 1;
    unsigned int overrideDisplayRawWiFiSignal : 1;
    unsigned int overridePersonName : 1;
    unsigned int overrideWiFiLinkWarning : 1;
    unsigned int overrideSecondaryCellularConfigured : 1;
    unsigned int overridePrimaryServiceBadgeString : 1;
    unsigned int overrideSecondaryServiceBadgeString : 1;
    unsigned int overrideQuietModeImage : 1;
    unsigned int overrideQuietModeName : 1;
    unsigned int overrideExtra1 : 1;
    struct OsmiumStatusBarRawData values;
};

#define OSMIUM_SB_PACKET_SIZE 876

static int32_t read_le32(const uint8_t *buf, size_t offset) {
    uint32_t v = ((uint32_t)buf[offset])
               | ((uint32_t)buf[offset + 1] << 8)
               | ((uint32_t)buf[offset + 2] << 16)
               | ((uint32_t)buf[offset + 3] << 24);
    return (int32_t)v;
}

static void write_le32(uint8_t *buf, size_t offset, int32_t value) {
    uint32_t v = (uint32_t)value;
    buf[offset]     = (uint8_t)(v & 0xFF);
    buf[offset + 1] = (uint8_t)((v >> 8) & 0xFF);
    buf[offset + 2] = (uint8_t)((v >> 16) & 0xFF);
    buf[offset + 3] = (uint8_t)((v >> 24) & 0xFF);
}

static void copy_fixed_cstr(char *dst, size_t dstCap, const uint8_t *src, size_t srcCap) {
    if (dstCap == 0) return;
    memset(dst, 0, dstCap);
    size_t maxCopy = dstCap - 1;
    if (srcCap < maxCopy) maxCopy = srcCap;
    size_t n = 0;
    while (n < maxCopy && src[n] != 0) {
        dst[n] = (char)src[n];
        n++;
    }
    dst[n] = '\0';
}

static void copy_cstr_to_packet(uint8_t *dst, size_t dstCap, const char *src, size_t srcCap) {
    if (dstCap == 0) return;
    memset(dst, 0, dstCap);
    size_t maxCopy = dstCap - 1;
    if (srcCap < maxCopy) maxCopy = srcCap;
    size_t n = 0;
    while (n < maxCopy && src[n] != '\0') {
        dst[n] = (uint8_t)src[n];
        n++;
    }
    dst[n] = 0;
}

size_t osmium_statusbar_override_data_size(void) {
    return sizeof(struct OsmiumStatusBarOverrideData);
}

size_t osmium_statusbar_encode_classic(
    const uint8_t *inPacket,
    size_t inLen,
    uint8_t *outBuf,
    size_t outCap
) {
    if (!inPacket || !outBuf || inLen < OSMIUM_SB_PACKET_SIZE || outCap < sizeof(struct OsmiumStatusBarOverrideData)) {
        return 0;
    }

    struct OsmiumStatusBarOverrideData data;
    memset(&data, 0, sizeof(data));

    int32_t overrideCarrier               = read_le32(inPacket, 0);
    int32_t overrideSecondaryCarrier      = read_le32(inPacket, 4);
    int32_t overrideCarrierBadge          = read_le32(inPacket, 8);
    int32_t overrideSecondaryCarrierBadge = read_le32(inPacket, 12);
    int32_t overrideTime                  = read_le32(inPacket, 16);
    int32_t overrideBattery               = read_le32(inPacket, 20);
    int32_t batteryCapacity               = read_le32(inPacket, 24);
    int32_t overrideGSMBars               = read_le32(inPacket, 28);
    int32_t gsmBars                       = read_le32(inPacket, 32);
    int32_t overrideSecondaryGSMBars      = read_le32(inPacket, 36);
    int32_t secondaryGsmBars              = read_le32(inPacket, 40);
    int32_t overrideWiFiBars              = read_le32(inPacket, 44);
    int32_t wifiBars                      = read_le32(inPacket, 48);
    int32_t overrideBreadcrumb            = read_le32(inPacket, 52);

    if (overrideCarrier) {
        data.overrideServiceString = 1;
        copy_fixed_cstr(data.values.serviceString, sizeof(data.values.serviceString), inPacket + 56, 100);
        copy_fixed_cstr(data.values.serviceCrossfadeString, sizeof(data.values.serviceCrossfadeString), inPacket + 56, 100);
    }
    if (overrideSecondaryCarrier) {
        data.overrideSecondaryServiceString = 1;
        data.values.secondaryCellularConfigured = 1;
        data.overrideSecondaryCellularConfigured = 1;
        copy_fixed_cstr(data.values.secondaryServiceString, sizeof(data.values.secondaryServiceString), inPacket + 156, 100);
        copy_fixed_cstr(data.values.secondaryServiceCrossfadeString, sizeof(data.values.secondaryServiceCrossfadeString), inPacket + 156, 100);
    }
    if (overrideCarrierBadge) {
        data.overridePrimaryServiceBadgeString = 1;
        copy_fixed_cstr(data.values.primaryServiceBadgeString, sizeof(data.values.primaryServiceBadgeString), inPacket + 256, 100);
    }
    if (overrideSecondaryCarrierBadge) {
        data.overrideSecondaryServiceBadgeString = 1;
        copy_fixed_cstr(data.values.secondaryServiceBadgeString, sizeof(data.values.secondaryServiceBadgeString), inPacket + 356, 100);
    }
    if (overrideTime) {
        data.overrideTimeString = 1;
        copy_fixed_cstr(data.values.timeString, sizeof(data.values.timeString), inPacket + 456, 64);
    }
    if (overrideBattery) {
        data.overrideBatteryCapacity = 1;
        data.values.batteryCapacity = batteryCapacity;
    }
    if (overrideGSMBars) {
        data.overrideGSMSignalStrengthBars = 1;
        data.values.GSMSignalStrengthBars = gsmBars;
    }
    if (overrideSecondaryGSMBars) {
        data.overrideSecondaryGSMSignalStrengthBars = 1;
        data.values.secondaryCellularConfigured = 1;
        data.overrideSecondaryCellularConfigured = 1;
        data.values.secondaryGSMSignalStrengthBars = secondaryGsmBars;
    }
    if (overrideWiFiBars) {
        data.overrideWiFiSignalStrengthBars = 1;
        data.values.WiFiSignalStrengthBars = wifiBars;
    }
    if (overrideBreadcrumb) {
        data.overrideBreadcrumb = 1;
        copy_fixed_cstr(data.values.breadcrumbTitle, sizeof(data.values.breadcrumbTitle), inPacket + 520, 256);
    }

    memcpy(outBuf, &data, sizeof(data));
    return sizeof(data);
}

int32_t osmium_statusbar_decode_classic(
    const uint8_t *rawBlob,
    size_t rawLen,
    uint8_t *outPacket,
    size_t outCap
) {
    if (!rawBlob || !outPacket || rawLen != sizeof(struct OsmiumStatusBarOverrideData) || outCap < OSMIUM_SB_PACKET_SIZE) {
        return 0;
    }

    struct OsmiumStatusBarOverrideData data;
    memcpy(&data, rawBlob, sizeof(data));
    memset(outPacket, 0, OSMIUM_SB_PACKET_SIZE);

    write_le32(outPacket, 0,  (int32_t)data.overrideServiceString);
    write_le32(outPacket, 4,  (int32_t)data.overrideSecondaryServiceString);
    write_le32(outPacket, 8,  (int32_t)data.overridePrimaryServiceBadgeString);
    write_le32(outPacket, 12, (int32_t)data.overrideSecondaryServiceBadgeString);
    write_le32(outPacket, 16, (int32_t)data.overrideTimeString);
    write_le32(outPacket, 20, (int32_t)data.overrideBatteryCapacity);
    write_le32(outPacket, 24, (int32_t)data.values.batteryCapacity);
    write_le32(outPacket, 28, (int32_t)data.overrideGSMSignalStrengthBars);
    write_le32(outPacket, 32, (int32_t)data.values.GSMSignalStrengthBars);
    write_le32(outPacket, 36, (int32_t)data.overrideSecondaryGSMSignalStrengthBars);
    write_le32(outPacket, 40, (int32_t)data.values.secondaryGSMSignalStrengthBars);
    write_le32(outPacket, 44, (int32_t)data.overrideWiFiSignalStrengthBars);
    write_le32(outPacket, 48, (int32_t)data.values.WiFiSignalStrengthBars);
    write_le32(outPacket, 52, (int32_t)data.overrideBreadcrumb);

    copy_cstr_to_packet(outPacket + 56,  100, data.values.serviceString, sizeof(data.values.serviceString));
    copy_cstr_to_packet(outPacket + 156, 100, data.values.secondaryServiceString, sizeof(data.values.secondaryServiceString));
    copy_cstr_to_packet(outPacket + 256, 100, data.values.primaryServiceBadgeString, sizeof(data.values.primaryServiceBadgeString));
    copy_cstr_to_packet(outPacket + 356, 100, data.values.secondaryServiceBadgeString, sizeof(data.values.secondaryServiceBadgeString));
    copy_cstr_to_packet(outPacket + 456, 64,  data.values.timeString, sizeof(data.values.timeString));
    copy_cstr_to_packet(outPacket + 520, 256, data.values.breadcrumbTitle, sizeof(data.values.breadcrumbTitle));
    copy_cstr_to_packet(outPacket + 776, 100, data.values.serviceCrossfadeString, sizeof(data.values.serviceCrossfadeString));

    return 1;
}
