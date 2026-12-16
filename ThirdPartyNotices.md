# Third-party notices

Better Meeting for macOS uses the Argmax Open-Source SDK, including WhisperKit
for transcription and SpeakerKit for speaker labels. The SDK uses the MIT license;
it also includes third-party code under separate terms. The app includes
`Argmax-LICENSE.txt` and `Argmax-NOTICES.txt`. Source and attribution:

https://github.com/argmaxinc/argmax-oss-swift

Sparkle provides in-app updates under the MIT license. Its license is included
in the app as `Sparkle-LICENSE.txt`. Source and attribution:

https://github.com/sparkle-project/Sparkle

FluidAudio provides the Parakeet engine under the Apache License 2.0. Its
license is included in the app as `FluidAudio-LICENSE.txt`, with the licenses
for its bundled components as `NemoTextProcessing-LICENSE.md`,
`fastcluster-LICENSE.md`, `vbx-LICENSE.md`, `JapaneseG2P-LICENSE.md`, and
`KokoroAneSpanishFrenchG2P-LICENSE.md`. Source and attribution:

https://github.com/FluidInference/FluidAudio

The Parakeet TDT 0.6B v3 model weights are downloaded by FluidAudio under the
Creative Commons Attribution 4.0 International license, © NVIDIA Corporation.
No model files are bundled with the app. Source and attribution:

https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3

The Parakeet Ultra model weights, moondream's post-training of Parakeet TDT
0.6B v3 (© NVIDIA Corporation), are downloaded by FluidAudio under the
Creative Commons Attribution 4.0 International license. No model files are bundled with the app. Source and
attribution:

https://huggingface.co/moondream/parakeet-ultra
https://huggingface.co/FluidInference/parakeet-ultra-coreml

The optional Parakeet CTC 110M model weights (used for Parakeet custom
vocabulary rescoring) are downloaded by FluidAudio under the Creative Commons
Attribution 4.0 International license, © NVIDIA Corporation. No model files are
bundled with the app. Source and attribution:

https://huggingface.co/nvidia/parakeet-tdt_ctc-110m
https://huggingface.co/FluidInference/parakeet-ctc-110m-coreml

The optional LocalVQE model weights (used for speakerphone acoustic echo
cancellation on separate-track calls) are downloaded by FluidAudio under the
Apache License 2.0. No model files are bundled with the app. Source and
attribution:

https://github.com/localai-org/LocalVQE
https://huggingface.co/FluidInference/localvqe-coreml
