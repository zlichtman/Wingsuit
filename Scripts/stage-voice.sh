#!/bin/zsh
# Only bundle runtime resources and licenses. Voice packs are managed in Settings.
set -euo pipefail
build="$1"
resources="$2"
mkdir -p "$resources/Licenses"
for bundle in KokoroCoreML_KokoroCoreML swift-bart-g2p_BARTG2P FluidAudio_LuxTtsG2pResources; do
    ditto --norsrc --noextattr "$build/release/$bundle.bundle" "$resources/$bundle.bundle"
done
for library in kokoro-coreml swift-bart-g2p; do
    cp -X "$build/checkouts/$library/LICENSE" "$resources/Licenses/$library.txt"
done
[[ -s "$resources/KokoroCoreML_KokoroCoreML.bundle/Contents/Resources/vocab_index.json" ]]
[[ -s "$resources/swift-bart-g2p_BARTG2P.bundle/Contents/Resources/bart_g2p.safetensors" ]]
cp -X "$build/checkouts/FluidAudio/LICENSE" "$resources/Licenses/FluidAudio.txt"
ditto --norsrc --noextattr "$build/checkouts/FluidAudio/ThirdPartyLicenses" "$resources/Licenses/FluidAudio"
cp -X "${0:A:h}/PocketTTS-LICENSE.txt" "$resources/Licenses/PocketTTS.txt"
cp -X "${0:A:h}/Supertonic3-NOTICE.txt" "$resources/Licenses/Supertonic3.txt"
