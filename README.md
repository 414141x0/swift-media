# swift-media

Sound, films and the photos that phones take, decoded on the processor. Written from scratch in memory-safe Swift, works in Embedded Swift, and depends on nothing but [swift-simd](https://github.com/414141x0/swift-simd) and [swift-parallel](https://github.com/414141x0/swift-parallel), which are as small as they sound.

```swift
import Film
import Sound

let sound = try SoundFile(bytes)                   // [UInt8]
sound.rate; sound.channels; sound.duration
let all = await sound.concurrentSamples()          // [Float], channel by channel within each sample
let second = sound.samples(44100..<88200)

var film = try FilmReader(bytes)
film.seek(to: 1200)                                // In units of film.track
while let picture = try film.next() {
    picture.time; picture.width; picture.pixels()  // Red, green, blue and 255 for each pixel
}
try await film.forEach { picture in                // The same on all cores, one picture after the other
    show(picture)
    return true                                    // Whether there is to be more
}

let words = try Movie(bytes.span).tracks.first { $0.hasCaptions }?.captions(in: bytes.span)   // Who says what, and when
let more = Caption.all(in: subtitles)              // The same from SubRip and WebVTT files

let photo = try Still(bytes)
let pixels = try await photo.concurrentPixels()    // Upright, with how opaque each pixel is
```

| Module | |
|---|---|
| `Sound` | MP3 and its older layers, AAC (LC), FLAC, Apple Lossless, Opus, Vorbis, and sound that isn't compressed in WAV, RF64, AIFF, AIFF-C, AU, CAF and Ogg. `SoundReader` reads piece by piece into memory of yours, for playing. `Stretcher` plays it faster or slower, with voices as high as they were |
| `Film` | H.264 and H.265 in MP4 and MOV files or on their own, VP8, VP9 and AV1 in WebM, Matroska and MP4 files, and HEIC and AVIF pictures. `Picture.forEachPart` and `Picture.mix` hand over the numbers of a picture as they are, and what makes colours of them, for a GPU |
| `Movies` | What is in MP4, MOV, M4A, HEIF, WebM and Matroska files: tracks, samples, titles, covers, captions, items and their properties |

## How right it is

- H.264: all 99 of the standard's test films that are progressive, with eight bits and colours for every 2 by 2 pixels, come out bit for bit as from FFmpeg.
- H.265: so do all 142 test films of the first edition, with 8 and 10 bits. FFmpeg doesn't read one of them; there every picture has the checksum that its film gives for it.
- VP8 and VP9: all test vectors of both formats that we tried come out bit for bit, with 8, 10 and 12 bits, and with pictures that change their size in the middle of a film.
- AV1: the same for all of its test vectors that we tried, with 8, 10 and 12 bits, film grain, and pictures that change their size. AVIF pictures with transparency, grids and turns have the size, the transparency and, but for how colours are blended between pixels, the colours that ImageIO gives them.
- FLAC, Apple Lossless and plain sound are exact. MP3 and AAC differ from FFmpeg by less than two millionths.
- Opus: speech is bit for bit what the reference decoder makes of the standard's test vectors, and everything else differs from it by less than its 16 bits can show, with any number of channels. Only what fills the gap of a lost packet is our own. Vorbis differs from FFmpeg by less than a ten-thousandth, back to files of the first betas.
- Damaged files are refused or show something. Tens of thousands of them, each damaged at random, are part of how this was made, and some of the tests. Where another decoder takes a damaged AV1 film without a word, both show the same: in 802 of 814 such films, and the standard's own decoder refuses the other 12.

## How fast it is

On an M4 Pro with 12 cores:

| | swift-media | Others |
|---|---|---|
| 1920 by 1080, H.264, 10 Mbit/s | 129 pictures a second on one core, 969 on all | FFmpeg, in assembly: 233 and 1478 |
| The same with 44 Mbit/s | 50 and 403 | 74 and 588 |
| 1920 by 1080, H.265, 2 Mbit/s | 167 and 846 | 399 and 1734 |
| 1920 by 1080, VP9, 6 Mbit/s | 159 and 725 | 330 and 1316 |
| 1920 by 1080, VP8, 9 Mbit/s | 217 and 1451 | 320 and 2174 |
| 1920 by 1080, AV1, 9 Mbit/s | 94 and 450 | 223 and 588, with dav1d |
| HEIC, 6016 by 6016 | 0.85 s; 0.11 s on all cores | ImageIO with Apple's hardware: 0.19 s |
| 2 minutes of MP3 | 72 ms | AudioToolbox: 86 ms |
| 2 minutes of AAC | 36 ms | AudioToolbox: 35 to 46 ms |
| 2 minutes of FLAC | 63 ms | AudioToolbox: 90 ms |
| 2 minutes of Opus, 128 kbit/s | 147 ms | FFmpeg with libopus: 174 ms |
| 2 minutes of Vorbis | 75 ms | FFmpeg: 71 ms, with libvorbis 143 ms |

Many pictures of a film are made at once. Each follows the ones it is made from as closely as its blocks allow, and gives away what is done in bands of 64 rows, which nobody changes any more. So nothing is shared that could change, and the result is the same on any number of cores, for damaged films too.

## What is missing

Interlaced H.264, more than 8 bits in H.264 or 10 in H.265, colours for every pixel or every other one, VP9 with colours for every pixel or every other one, AV1 and AVIF with colours for every pixel or every other one, the upper half of HE-AAC, and all writing but of WAV files.

## Patents

H.264, H.265 and HEIC are covered by patents in many countries. Who ships a decoder for them may need a licence, however it was written. The licence of this package covers its code only.

## Checks

`swift test -c release -Xswiftc -enable-testing` runs the tests, and `Tools/audit.sh` compiles all of it as Embedded Swift with strict memory safety and looks for unsafe code.
