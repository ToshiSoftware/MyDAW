# Channel Meter: Design

2026-12-28. Implemented in V5.3.

## 1. Purpose and operation

Look closely at one mixer channel with large meters and a spectrum.

- Every mixer strip (tracks, instruments, their extra outputs, buses, FX, MASTER) has a green meter button: right of M/S on tracks and FX, right of "STEREO OUT" on MASTER.
- Pressing it shows that channel. Pressing another channel's button switches to that one. Pressing the same button again, or the window's red button, closes the meter.
- One channel is shown at a time. Deleting the channel or opening another project closes the meter.
- The window's position is kept after closing it and after quitting MyDAW. So are the settings such as the meter types.

## 2. Screen (780 × 430 pt)

| Place | Content |
|---|---|
| Top | The channel's color and name (25 pt); on the right, the graph and peak hold switches |
| Left | IN: type switch, vertical meter, maximum |
| Center | Spectrum (blue) and peak hold curve (orange) |
| Right | OUT: laid out as IN; its type is chosen separately |

- With the mouse over the graph, the frequency, note and level there are shown.
- Clicking the graph resets the peak curve. Clicking the IN or OUT meter resets its maximum and integrated loudness.

## 3. Which signal is shown

MyDAW's faders come **before** the plug-ins, on tracks, buses, FX and MASTER alike.

```
channel input ─●IN─ fader ─ plug-ins ─ volume automation ─ pan ─●OUT─ destination
```

| Display | Taken at |
|---|---|
| IN | What comes into the channel (just before the fader); it moves even with the fader down or the channel muted |
| OUT | The channel's final output, the same point as the mixer's channel meter |
| Graph | `OUTPUT` (the initial setting, the same point as OUT) or `INPUT` (the same point as IN) |

The first requirements, "just before the fader" and "right after the fader", are both before the plug-ins, where the effect of an EQ cannot be seen. After the evaluation the two points became INPUT, what comes into the channel, and OUTPUT, its final output, with the graph on OUTPUT at first (decided 2026-12-28).

## 4. Meter types

| Type | Specification |
|---|---|
| PEAK | Sample peak (dBFS). Instant rise, 20 dB/s fall. The white line holds the peak for 1.5 s |
| VU | Needle movement: 99 % in 300 ms, about 1 % overshoot. 0 VU = a sine at −18 dBFS. Scale even in amplitude |
| RMS | Mean over 300 ms (dBFS). A sine reads 3 dB below its peak, as in the AI analysis commands |
| LOUD | LUFS to ITU-R BS.1770. The bar is M (400 ms), the white line S (3 s), the numbers M/S/I (integrated, gated) |

All four are always measured together, so the level is right as soon as the type is switched.

## 5. Spectrum

- 20 Hz to 20 kHz (logarithmic), +6 to −96 dB, 560 points.
- Lows use a 16384-point FFT (steps of about 3 Hz), highs a faster 4096-point one, crossing over between 1.2 and 2.4 kHz. At 96 kHz and above the sizes grow to keep the same resolution.
- Each point is the level in a band 1/24 octave wide. A sine reads its peak level at any frequency. Pink noise is flat above about 300 Hz.
- The mean power of L and R is shown, so opposite phases do not cancel.
- The curve falls at 36 dB/s. The peak curve holds for 3 seconds and then falls slowly, or stays until clicked (∞).

## 6. Implementation

| File | Role |
|---|---|
| `Sources/Audio/ChannelMeterCapture.swift` | Ring buffers from the render thread to the meter (one for IN, one for OUT) |
| `Sources/Audio/ChannelMeterAnalyzer.swift` | Measures the meters and the spectrum (on its own queue) |
| `Sources/Audio/ChannelMeterHost.swift` | The channel shown, the window, the mixer's button |
| `Sources/Views/ChannelMeterView.swift` | Drawing (AppKit; still and moving parts are separate views) |

- The running engine is never rewired and no taps are used. MyDAW's own units, already in the path, copy the audio into the rings while they are told to, so channels can be switched during playback and recording without touching the sound.
- **The fader moved:** the signal before an `AVAudioMixerNode`'s volume cannot be taken, so a track's fader moved into the `MonoDownmixAudioUnit` right after it. FX channels got one such unit. MASTER got one before its fader, only to take the signal. Fader changes are smoothed over 5 ms.
- An FX channel's mute comes after the point where OUT is taken, so a muted FX channel hands over silence.
- While the engine is stopped the meters are fed silence and fall.

## 7. Results

| Item | Result |
|---|---|
| Export before and after the change (tracks, mono, mute, bus, two FX, plug-ins, MASTER) | Every sample identical (difference 0) |
| IN/OUT levels (track, muted track, bus, FX, muted FX, MASTER) | Within ±0.1 dB of the calculated values |
| PEAK/RMS/VU/LUFS (44.1/48/96/192 kHz) | Within 0.05 dB (LUFS within 0.1 LU) |
| Gating of the integrated loudness (signal modeled on the EBU test) | −23.1 LUFS (correct: −23.0) |
| Level of sines in the spectrum (31 Hz to 15 kHz) | Within 0.5 dB |
| Load (share of one core, only while shown) | About 0.7 % measuring, about 8 % drawing |

## 8. Next

- The Windows version has not been started.
