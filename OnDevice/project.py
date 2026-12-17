"""Retain the pinned cell-use native target graph and licenses; swap only its demo host."""
import plistlib
from pathlib import Path

sdk = Path(__file__).resolve().parents[1] / ".build/cell-use"
spec = (sdk / "project.yml").read_text()
assert spec.count("      - path: Examples/CellUseDemo") == 1
spec = spec.replace("CellUseDemo", "MuseDiveLocal")
start = spec.index("      - path: Examples/MuseDiveLocal")
end = spec.index("      - path: THIRD_PARTY_NOTICES.md", start)
spec = spec[:start] + """      - path: ../../OnDevice/App
      - path: ../../Sources/Core/CommandGate.swift
      - path: ../../Sources/Core/PilotPlan.swift
      - path: ../../Sources/Core/MuseCallProbe.swift
      - path: ../../Sources/Core/MuseVoice.swift
      - path: ../../Sources/Core/MusePairing.swift
      - path: ../../Sources/Core/MuseNoise.swift
      - path: ../../Sources/App/IntentTrace.swift
      - path: ../../Sources/App/Assets.xcassets
      - path: ../../Sources/Device/MuseBridge.swift
      - path: ../../Sources/Device/MuseBridge+CallProbe.swift
      - path: ../../Sources/Device/MuseBridge+Voice.swift
      - path: ../../Sources/Device/VoiceIO.swift
      - path: ../loopback/Loopback-Licenses
        buildPhase: resources
        type: folder
""" + spec[end:]
spec = spec.replace("      - target: DeviceHubLive\n        embed: false", """      - framework: ../loopback/MuseLoopback.xcframework
        embed: false
      - target: DeviceHubLive
        embed: false""")
spec = spec.replace("INFOPLIST_FILE: Config/Info.plist", """INFOPLIST_FILE: LocalInfo.plist
        ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon
        SWIFT_ACTIVE_COMPILATION_CONDITIONS: "$(inherited) CELL_USE"
        SWIFT_VERSION: "5.0"
        SWIFT_INCLUDE_PATHS: "$(inherited) $(PROJECT_DIR)/../../OnDevice/Loopback/include"
        SWIFT_STRICT_CONCURRENCY: minimal""")
(sdk / "MuseDiveLocal.yml").write_text(spec)
with (sdk / "Config/Info.plist").open("rb") as f:
    info = plistlib.load(f)
info.update(CFBundleDisplayName="MuseDive Local",
            BGTaskSchedulerPermittedIdentifiers=["$(PRODUCT_BUNDLE_IDENTIFIER).musedive.*"],
            NSMicrophoneUsageDescription="録音した依頼を、送信ボタンを押したときに Muse に送ります。",
            NSLocalNetworkUsageDescription="この iPhone の開発者向けサービスに接続して画面を読み取り、操作します。")
with (sdk / "LocalInfo.plist").open("wb") as f:
    plistlib.dump(info, f)
