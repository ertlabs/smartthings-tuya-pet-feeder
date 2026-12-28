# Tuya Pet Feeder (Local) — SmartThings Edge driver

A SmartThings Edge driver for Tuya Wi-Fi pet feeders, talking to the device
**over the local network** with the Tuya 3.3 protocol. The Tuya cloud is used
once, to read the device's local key, and never again at runtime.

Written against a **PAF-40PCS-WBR3** (Tuya product category `cwwsq`). Other
feeders in the same category are likely to work, but see *Check your own data
points* below before assuming it.

## What it gives you

| Capability | What it does |
|---|---|
| `feederOperatingState` | Shows `idle` / `feeding`, and a **Feed** button |
| `feederPortion` | How much the last feed actually dispensed, and the portion the next one will use |
| `refresh` | Read the device now |

These are **standard SmartThings capabilities**, not custom ones. That matters
more than it looks: a driver built on custom capabilities also needs a
published presentation for each one, and a profile rename every time one
changes, or the app silently draws nothing. None of that applies here, and
the Aqara pet feeder speaks the same two capabilities, so two different
feeders read the same way in the app.

Both directions have been measured on the real device: reading (state and the
amount last dispensed) and writing (a **Feed** press turning the auger).

### Which portion a Feed press uses

The driver adopts the amount the device itself is holding. Every poll reads
data point 3 (`manual_feed`, the last amount the device was told to dispense)
and remembers it, so the driver and the Tuya app agree after a feed started
from either one. Change it with the portion slider before pressing **Feed**,
not after.

**The Feed button does not ask for confirmation.** It dispenses immediately,
with whatever portion is currently stored.

## What it does not give you

**There is no food-level reading.** The device does not report whether the
hopper is empty, so no "out of food" alert can be built from it. This is a
limit of the hardware, not of the driver.

**There is no jam or fault reporting** in the device's documented data points
either. If the auger sticks, nothing in the standard set says so.

Both of these were checked against the device's own data point list, not
assumed from the product category.

### The one loose end: data point 14

The device reports a data point numbered **14** that is absent from Tuya's own
name map. It read `0` at every poll during development. It could be the fault
or hopper signal the documented set lacks, or it could be unrelated.

Rather than guess, the driver **logs its value on every poll**. If you ever
see the feeder jam or run empty, check the driver log around that moment: if
DP 14 moved, that is what it means, and it can then be mapped properly.

## Data points

Read from the device itself with `tinytuya`, not from the generic category
template:

| DP | Name | Type | Range | Used for |
|---|---|---|---|---|
| 1 | `meal_plan` | Raw | — | Not exposed — an opaque schedule blob |
| 3 | `manual_feed` | Integer | 1–40 | Written to dispense |
| 4 | `feed_state` | Enum | `standby` / `feeding` / `done` | Operating state |
| 9 | `factory_reset` | Boolean | — | **Deliberately not exposed** |
| 14 | *unknown* | Integer | — | Logged only |
| 15 | `feed_report` | Integer | 0–40 | Amount actually dispensed |

`factory_reset` is left out on purpose. It is not a button that belongs next
to a feed button.

`feed_state` has three values and the capability has two, so `done` is mapped
to `idle`: a finished portion leaves the feeder idle, and there is no separate
"finished" state to show.

## The feeding schedule stays in the Tuya app

The Tuya app's *Feed Plans* screen is stored on the device, in data point 1
(`meal_plan`), as an opaque binary blob. This driver does not write it, and
cannot without first working out its format.

That is not much of a loss, and arguably the right place for it. A schedule
held on the device runs whether or not the hub, this driver or the internet
are working. Moved into a SmartThings routine, a feeding would depend on all
three.

Use SmartThings routines for the **conditional** feeds instead — away from
home, a button press, a condition the device cannot know about. Two actions
are available: set the portion, then start feeding.

**The device's own schedule and a SmartThings routine do not know about each
other.** Put the same time in both and the animal is fed twice.

## Setting it up

### 1. Get the local key

The local key is Tuya's equivalent of a device password. It is not visible
anywhere in the Tuya Smart app; it has to be read once through Tuya's
developer platform.

1. Create a free account at [iot.tuya.com](https://iot.tuya.com).
2. **Cloud → Create Cloud Project.** Set *Development Method* to **Smart
   Home**, and pick the **data center that matches your app account's region**
   — if it does not match, your devices never appear. The free tier allows one
   data center, but it can be changed later.
3. Authorize the project when asked (IoT Core is the service that matters).
4. **Devices → Link App Account → Add App Account**, then scan the QR code
   from the Tuya Smart app (*Me → scan icon*).
5. On your computer:

   ```
   pip install tinytuya
   python -m tinytuya wizard
   ```

   Answer with the project's Access ID and Access Secret, any device id, and
   your region. Say yes to downloading the name mappings and to polling local
   devices.

The wizard writes `devices.json`, which contains the **local key in plain
text**. Keep it out of any repository — this one's `.gitignore` lists it, but
the safer habit is to keep those files in a different folder entirely.

**The key changes if you reset or re-pair the device in the Tuya app.** If the
driver suddenly cannot reach a device that is plainly on the network, that is
the first thing to check.

### 2. Reserve the IP address

The driver is given a fixed address, so reserve it in your router's DHCP. If
you use UniFi, read the address it pre-fills **before** you save: it suggested
the wrong subnet entirely for this device.

### 3. Add the device

Install the driver, then in the SmartThings app choose **Add device → Scan
nearby**. One device is created. Open its settings and fill in:

- **IP Address** — the reserved address
- **Device ID** — from the Tuya platform, or from `devices.json`
- **Local Key** — from `devices.json`

It appears offline until all three are filled in; that is deliberate, rather
than reporting a device it cannot reach as present.

## Check your own data points

If your feeder is a different model, confirm the numbers before trusting this
driver's mapping. After running the wizard:

```python
import tinytuya, json
d = json.load(open("devices.json"))[0]
dev = tinytuya.Device(d["id"], d["ip"], d["key"])
dev.set_version(3.3)
print(dev.status())
print(d.get("mapping"))
```

The `mapping` is Tuya's own name for each number. If yours differs from the
table above, the constants at the top of `src/init.lua` are the only place
that needs changing.

## Protocol notes

Tuya 3.3 is the straightforward version: AES-128-ECB with the local key used
directly, a CRC-32 over each frame, and no session negotiation. Versions 3.4
and 3.5 negotiate a session key first; **this driver does not implement that**
and says so plainly rather than failing in a confusing way.

Each request opens a TCP connection to port 6668, sends one frame, reads the
answer and closes. The device drops idle connections anyway, so holding one
open buys nothing.

### The `gwId` field in control packets

Tuya 3.3 control and query packets carry device-identity fields. The query
has always sent `gwId`, `devId` and `uid`; the control (write) packet used to
send only `devId` and `uid`. The `cwwsq` feeder this driver was written on
writes fine either way, so this went unnoticed.

It is not universal. On the `ygwsq` fish/turtle feeders, the control packet is
**ignored unless `gwId` is present** — the device acknowledges the frame but
does not turn the auger. The driver now sends `gwId` on writes too, matching
the query, so the same code works on both families with no downside to
`cwwsq`.

Thanks to **Wajo357** on the SmartThings Community, who traced this on a
`ygwsq` feeder and reported it.

## Licence

The driver code here is mine to license; see `LICENSE`.
