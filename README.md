# swift-media

Sound, films and the photos that phones take, read and written on the processor. Written from scratch in memory-safe Swift, works in Embedded Swift, and depends on nothing but [swift-simd](https://github.com/414141x0/swift-simd) and [swift-parallel](https://github.com/414141x0/swift-parallel), which are as small as they sound.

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

let words = try Movie(bytes).tracks.first { $0.hasCaptions }?.captions(in: bytes)   // Who says what, and when
let more = Caption.all(in: subtitles)              // The same from SubRip and WebVTT files

let photo = try Still(bytes)
let pixels = try await photo.concurrentPixels()    // Upright, with how opaque each pixel is
```

A large film doesn't have to be in memory. Say how to read a part of it, and only what is needed is read:

```swift
let source = MediaSource(count: size) { range in read(file, range) }   // [UInt8]
let movie = try Movie(source, samples: .later)
var film = try FilmReader(source, movie.tracks.first { $0.kind == .picture })
let sound = try SoundFile(source, movie.tracks[1])
```

An MP4 film of 2.9 GB is open after 12 ms that way, and takes 36 MB. Matroska files have no list of what is where, so with `.later` they aren't searched for it: samples are found when it is their turn.

Writing is as short:

```swift
var film = FilmWriter(width: 1920, height: 1080)
film.quality = 0.6                                 // Or film.bitsPerSecond = 8_000_000
let (pictures, frames) = try await film.write { i in
    i < 300 ? FilmPicture(pixels: draw(i), width: 1920, height: 1080) : nil
}
let (sound, packets) = await samples.track(.aac(bitsPerSecond: 192_000))

var movie = MovieWriter()
movie.titles = [("©nam", "Holidays")]
movie.add(pictures, from: frames)
movie.add(sound, from: packets)
let file = movie.file()                            // An MP4 file that can be played while it is loaded

samples.flac(.int24); samples.wav(.float32)        // Sound of its own
await samples.m4a(.aac(bitsPerSecond: 128_000))
```

| Module | |
|---|---|
| `Sound` | MP3 and its older layers, AAC (LC), FLAC, Apple Lossless, Opus, Vorbis, and sound that isn't compressed in WAV, RF64, AIFF, AIFF-C, AU, CAF and Ogg. `SoundReader` reads piece by piece into memory of yours, for playing. `Stretcher` plays it faster or slower, with voices as high as they were. Writes AAC, FLAC and WAV |
| `Film` | H.264 and H.265 in MP4 and MOV files or on their own, VP8, VP9 and AV1 in WebM, Matroska and MP4 files, and HEIC and AVIF pictures. `Picture.forEachPart` and `Picture.mix` hand over the numbers of a picture as they are, and what makes colours of them, for a GPU. Writes H.264 |
| `Movies` | What is in MP4, MOV, M4A, HEIF, WebM and Matroska files: tracks, samples, titles, covers, captions, items and their properties. Writes MP4 with tracks of any kind, also those of another film as they are |

## How right it is

- H.264: all 171 of the standard's test films with eight bits and colours for every 2 by 2 pixels that we tried come out bit for bit as from FFmpeg. 72 of them are interlaced, with fields, with pairs of blocks that choose, and with both. So do the 18 with ten bits or colours for every other pixel, and 114 of 116 films from x264 with 8 or 10 bits and any number of colours, interlaced and without any loss too. Of the other two, x264 itself had the pictures that we have for one, and one asks for something that the standard forbids. With 14 bits and a colour for every pixel, 52 pictures of the standard's films were tried and are right. Those whose colours are three pictures of their own are refused, as in FFmpeg. Films with the blocks of a picture in any order, or with what only the Extended profile has, are refused.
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
| 1920 by 1080, H.264, 0.7 Mbit/s with 8 bits, and with 10 bits and colours as in 4:2:0, 4:2:2 and 4:4:4 | 364 on one core, and 274, 235 and 191 | |
| 1920 by 1080, interlaced H.264, 9 Mbit/s | 175 and 840 | 550 and 1670 |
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

### Writing

| | swift-media | Others |
|---|---|---|
| 1920 by 1080, H.264, quality 0.6 | 92 pictures a second on one core, 450 on all | x264 veryfast, in assembly: 165 and 895 |
| 12 minutes of AAC, 128 kbit/s | 0.21 s | AudioToolbox: 3.7 s; FFmpeg: 6.6 s |
| 12 minutes of FLAC | 1.27 s on one core, 0.40 s on all, 64.5 MB | flac: 1.0 s |

Films are written with pictures that are made from those on both sides. Pictures of half the size are looked at first, to see how many of them belong together, where something else begins, and which blocks later ones are made from. How many bits that takes for the same quality, against x264 with the presets veryfast and superfast, for 120 pictures of each and four qualities:

| | veryfast: PSNR, SSIM | superfast: PSNR, SSIM |
|---|---|---|
| Colours that flow slowly | 14 % less, 13 % less | 38 % less, 37 % less |
| Rocks from above, with noise | 12 % less, 14 % less | 25 % less, 24 % less |
| The same, passing fast in all directions | 72 % less, 73 % less | 76 % less, 76 % less |
| Six scenes of 13 to 29 pictures | 9 % less, 8 % less | 31 % less, 34 % less |
| A test picture, drawn | 7 % more, 10 % more | 9 % less, 10 % less |
| Zooming into a fractal | 3 % more, 15 % more | 3 % less, 3 % more |

These are only a few clips, three of them made for this. x264 is used as it comes, with `psy-rd`, which is meant to look better and measures worse. Its slower presets need fewer bits than these.

FLAC files are between 1.2 % smaller and 0.2 % larger than those of flac's usual setting. Sound in AAC has the same amount of noise everywhere against what is heard, by a simple model of the ear. For three pieces of music at 128 kbit/s, 13 to 17 % of it is above what that model lets pass, against 21 to 33 % with the other two. For sharp clicks in faint hiss it is the other way round, 63 against 30 and 57 %. Nobody has compared them by listening.

## What is missing

More than 10 bits in H.265, or colours for every pixel or every other one, VP9 with colours for every pixel or every other one, AV1 and AVIF with colours for every pixel or every other one, the upper half of HE-AAC, and writing anything but H.264, AAC, FLAC and WAV.

## Patents

H.264, H.265 and HEIC are covered by patents in many countries. Who ships something that reads or writes them may need a licence, however it was written. The licence of this package covers its code only.

## Checks

`swift test -c release -Xswiftc -enable-testing` runs the tests, and `Tools/audit.sh` compiles all of it as Embedded Swift with strict memory safety and looks for unsafe code.
