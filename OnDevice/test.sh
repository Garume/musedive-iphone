#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
bash OnDevice/prepare.sh --sources
out="$PWD/.build/local-tests"
mkdir -p "$out"
swiftc -frontend -parse -D CELL_USE OnDevice/App/*.swift Sources/Core/*.swift Sources/Device/MuseBridge*.swift \
  Sources/Device/VoiceIO.swift Sources/App/IntentTrace.swift .build/cell-use/Runtime/Sources/CellUseRuntime/CellUseConnection.swift
swiftc -emit-module -emit-module-path "$out/CellUse.swiftmodule" -emit-library -static -module-name CellUse \
    .build/cell-use/Sources/CellUse/*.swift -o "$out/libCellUse.a"
python3 OnDevice/Native/bootstrap.py
swiftc -emit-module -emit-module-path "$out/DeviceHubCore.swiftmodule" -emit-library -static -module-name DeviceHubCore \
    .build/cell-use/.build/devicehub/Packages/DeviceHubKit/Sources/DeviceHubCore/*.swift -o "$out/libDeviceHubCore.a"
swiftc -I "$out" -L "$out" -lCellUse -lDeviceHubCore Sources/Core/{CommandGate,PilotPlan}.swift \
    OnDevice/App/{LocalController,LocalTools,NativeInput,DirectAgent,ChatGPTProtocol,ChatGPTSignature,LoopbackConfiguration,RunHistory,ActionPolicy,ActionCommand,DeveloperPreparationDiagnostic,SessionContinuity}.swift OnDevice/Tests/{Driver,ChatGPTTests,V2Tests,ContinuityTests}.swift -o "$out/driver"
"$out/driver"
