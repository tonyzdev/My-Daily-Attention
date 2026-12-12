// swift Tests/UpdateCheck.swift build/ReleaseData/Build/Products/Release/MyDailyAttention.app
import Foundation

let app = URL(fileURLWithPath: CommandLine.arguments[1])
let plist = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
let info = try PropertyListSerialization.propertyList(from: plist, format: nil) as! [String: Any]
let id = info["CFBundleIdentifier"] as! String
let expected = "https://github.com/tonyzdev/My-Daily-Attention/releases/latest/download/appcast-\(id).xml"
precondition(info["SUFeedURL"] as? String == expected)
precondition(info["SUEnableAutomaticChecks"] as? Bool == true)
precondition(info["SUAutomaticallyUpdate"] as? Bool == false)
precondition(info["SUScheduledCheckInterval"] as? Int == 86400)
precondition(info["SUVerifyUpdateBeforeExtraction"] as? Bool == true)
precondition(info["SURequireSignedFeed"] as? Bool == true)
precondition(Data(base64Encoded: info["SUPublicEDKey"] as! String)?.count == 32)
let framework = app.appendingPathComponent("Contents/Frameworks/Sparkle.framework")
for tool in ["Sparkle", "Autoupdate", "Updater.app/Contents/MacOS/Updater"] {
    precondition(FileManager.default.isExecutableFile(atPath: framework.appendingPathComponent(tool).path), tool)
}
print("Embedded updater checks passed")
