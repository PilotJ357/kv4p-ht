# TestFlight notes: firmware 19 release

Paste everything below the line into "What to Test".

---

UPDATE YOUR RADIO FIRST
This version only works with kv4p HT firmware 19 (release 2.1.0.1) or newer. With older firmware the app disconnects and says "Radio update required".

How to update:
1. Plug the radio into a computer with USB.
2. Open kv4p.com/firmware.html and install the latest firmware.
3. Unplug it, turn the radio off and on, then scan again in the app.

You need the USB update even if you already use the radio over Bluetooth. If a radio doesn't show up after using USB, turn it off and on: USB turns its Bluetooth off.

NEW
- Monitor: hold the button next to Squelch to open squelch and hear weak signals.
- Buttons on the radio's case work for PTT, Monitor or "Beacon now". Choose in Settings > Radio buttons. They only work while the app is open on screen.
- Pre- and de-emphasis setting under Audio filters, for more natural voice with other FM radios.
- Radios show their own name, so you can tell two apart.
- If the radio's firmware crashed, More > Device & Firmware shows a report you can share.

CHANGED
- PTT shows WAIT until the radio really transmits, then ON AIR.
- If the radio refuses a channel, the app goes back to the previous one and tells you.
- If the radio stops transmitting by itself, the app stops too and tells you why.
- TX time-out is 1, 2 or 3 minutes. The radio cuts off just after 3 minutes, so longer options and "Off" are gone.
- Beacons on a fixed frequency no longer retune the app.
- 12.5 kHz channels such as 145.0125 show and tune all four decimals.
- You can cancel a connection that is taking too long.
- Your voice is sent in fewer Bluetooth packets, which should mean fewer dropouts with a Bluetooth headset.

PLEASE TEST
- PTT right after changing channel, and on a repeater with an offset.
- Buttons on the radio, including locking the phone while one is held (it must stop transmitting).
- Beacon now while listening on another frequency.
- Talking for 30 seconds or more through AirPods or another Bluetooth headset.
- Walking out of range while transmitting.
