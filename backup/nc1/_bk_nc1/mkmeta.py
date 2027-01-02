import plistlib, uuid, os

bid = "com.example.iosVoiceCall"
meta = {
    "MCMMetadataIdentifier": bid,
    "MCMMetadataInfo": {
        "com.apple.MobileInstallation.ContentProtectionClass": 0,
        "StaticDiskUsage": 0,
    },
    "MCMMetadataVersion": 8,
    "MCMMetadataContentClass": 1,
    "MCMMetadataUUID": str(uuid.uuid4()).upper(),
    "MCMMetadataCreator": "com.apple.installd",
    "MCMMetadataSchemaVersion": 0,
    "MCMMetadataActiveDPClass": 0,
}
with open(r"files\meta_ours.plist", "wb") as f:
    plistlib.dump(meta, f, fmt=plistlib.FMT_BINARY)

bmeta = {
    "$version": 100000,
    "$archiver": "NSKeyedArchiver",
    "$top": {"root": plistlib.UID(1)},
    "$objects": [
        "$null",
        {
            "placeholderFailureReason": plistlib.UID(6),
            "watchKitAppExecutableHash": plistlib.UID(0),
            "placeholderFailureUnderlyingErrorSource": plistlib.UID(6),
            "autoInstallOverride": plistlib.UID(6),
            "installDate": plistlib.UID(2),
            "installBuildVersion": plistlib.UID(4),
            "installType": plistlib.UID(5),
            "linkedChildBundleIDs": plistlib.UID(0),
            "linkedParentBundleID": plistlib.UID(0),
            "$class": plistlib.UID(7),
            "placeholderFailureUnderlyingError": plistlib.UID(0),
            "alternateIconName": plistlib.UID(0),
        },
        {"NS.time": 754409492.098456, "$class": plistlib.UID(3)},
        {"$classname": "NSDate", "$classes": ["NSDate", "NSObject"]},
        "22B91",
        6,
        0,
        {"$classname": "MIBundleMetadata", "$classes": ["MIBundleMetadata", "NSObject"]},
    ],
}
with open(r"files\bmeta_ours.plist", "wb") as f:
    plistlib.dump(bmeta, f, fmt=plistlib.FMT_BINARY)

print("ok", os.path.getsize(r"files\meta_ours.plist"), os.path.getsize(r"files\bmeta_ours.plist"))
