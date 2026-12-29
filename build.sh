#!/bin/zsh
set -eu
cd "${0:A:h}"
mkdir -p .build
xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -swift-version 5 Sources/AudioScheduling.swift Sources/OutputBuffer.swift -O -I Sources/OSTAudio -I Sources/CZlib Sources/OST.swift Sources/BedCoverageChecks.swift Sources/L2Protocol.swift Sources/RecordPipeline.swift Sources/CoreOutput.swift Sources/PlaybackMetrics.swift Sources/Playback.swift Sources/main.swift -o .build/ost-receiver -framework AVFoundation -framework AudioToolbox -framework CryptoKit -framework Security -lz

xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -swift-version 5 Sources/AudioScheduling.swift -O -I Sources/CZlib -I Sources/CPCap Sources/L2Interfaces.swift Sources/L2Protocol.swift Sources/L2Capture.swift -o .build/ost-l2-capture -lpcap -lz
