# Symphonia Vorbis Codec

[<img alt="Docs.rs" src="https://img.shields.io/badge/docs.rs-symphonia_codec_vorbis-brightgreen?style=for-the-badge" height="22"/>](https://docs.rs/symphonia-codec-vorbis)

Vorbis decoder for Project Symphonia.

> [!NOTE]
> This crate is part of Symphonia. Please use the [`symphonia`](https://crates.io/crates/symphonia) crate instead of this one directly.

## License

Symphonia is provided under the MPL v2.0 license. Please refer to the LICENSE file for more details.

## Contributing

Symphonia is a free and open-source project that welcomes contributions! To get started, please read our [Contribution Guidelines](https://github.com/pdeljanov/Symphonia/blob/main/CONTRIBUTING.md).

## Local changes in Pereliv

Based on [symphonia-codec-vorbis 0.6.1](https://crates.io/crates/symphonia-codec-vorbis/0.6.1).
Backported the [inverse coupling order](https://github.com/pdeljanov/Symphonia/pull/604)
and the [per-channel residue bounds](https://github.com/pdeljanov/Symphonia/pull/592)
for multichannel streams. The two Cargo patches can be dropped once these
fixes ship in the pinned release.
