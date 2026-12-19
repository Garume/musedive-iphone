"""Materialize the app-owned project specification and Info.plist."""
import plistlib
from pathlib import Path

sdk = Path(__file__).resolve().parents[1] / ".build/cell-use"
(sdk / "MuseDiveLocal.yml").write_text((Path(__file__).parent / "project.yml").read_text())
with (sdk / "Config/Info.plist").open("rb") as f:
    info = plistlib.load(f)
info.update(CFBundleDisplayName="MuseDive Local",
            UIBackgroundModes=["audio", "processing"],
            BGTaskSchedulerPermittedIdentifiers=["$(PRODUCT_BUNDLE_IDENTIFIER).musedive.*"],
            NSMicrophoneUsageDescription="録音した依頼を、送信ボタンを押したときに Muse に送ります。",
            NSLocalNetworkUsageDescription="この iPhone の開発者向けサービスに接続して画面を読み取り、操作します。")
with (sdk / "LocalInfo.plist").open("wb") as f:
    plistlib.dump(info, f)
