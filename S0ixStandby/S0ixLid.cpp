// S0ixLid.cpp — two opt-in helpers for a lid (or button) whose GPE macOS
// doesn't arm for Deep Idle (#39, Surface Laptop 3). Neither does anything
// without its boot-arg.
//
// s0ixhaltgpe=<list>   GPE numbers (hex or decimal, comma separated), e.g.
//   s0ixhaltgpe=0x4d. Each one's GPE0_EN bit is set for the Deep Idle halt
//   only (last thing before it, after macOS armed its own wake GPEs) and put
//   back at the active action. For a lid GPE without _PRW: macOS keeps
//   handling it at runtime (with _PRW it treats it as wake-only, and lid
//   close stops working), and the halt still wakes on it. The status bit is
//   left set at wake, so macOS's ACPI runs the handler when it re-enables the
//   GPE. Same mechanism as -s0ixecwake for the EC GPE.
//
// s0ixlidpoll=<METHOD> / s0ixlidpollms=<N>   evaluate METHOD (1-4 ACPI name
//   characters, e.g. LPOL) on the lid device (_HID PNP0C0D) every N ms
//   while awake (default 1000, 100-10000), for firmware where the lid's GPE
//   handler has to be polled. METHOD comes from the user's own SSDT; nothing
//   is assumed about the lid's name or its handler. Paused from the sleep
//   action to the end of the wake action; stops after 20 failures in a row.

#include "S0ixStandby.hpp"
#include <IOKit/IOLib.h>
#include <IOKit/acpi/IOACPIPlatformDevice.h>
#include <architecture/i386/pio.h>
#include <pexpert/pexpert.h>

#define LOG(fmt, ...)  s0ixLog(fmt, ##__VA_ARGS__)

static const uint32_t kSleepTypeDeepIdle = 7;   // kIOPMSleepTypeDeepIdle

static inline void snAdd(size_t &n, size_t cap, int r)
{
	if (r <= 0 || cap == 0 || n >= cap) return;
	size_t add = (size_t)r;
	n = (add < cap - n) ? (n + add) : (cap - 1);
}

static bool acpiNameOk(const char *s)
{
	size_t n = strlen(s);
	if (n < 1 || n > 4) return false;
	for (size_t i = 0; i < n; i++)
		if (!((s[i] >= 'A' && s[i] <= 'Z') || (s[i] >= '0' && s[i] <= '9') || s[i] == '_')) return false;
	return !(s[0] >= '0' && s[0] <= '9');
}

void S0ixStandby::setupHaltGpe()
{
	char arg[96] = {};
	if (!s0ixBootArgString("s0ixhaltgpe", arg, sizeof(arg))) {
		uint64_t probe = 0;
		if (!PE_parse_boot_argn("s0ixhaltgpe", &probe, sizeof(probe))) return;   // not set
		arg[0] = 0;                                                               // a number: below
	}
	char buf[220];
	size_t n = 0;
	uint32_t count = 0;
	const char *p = arg;
	while (*p) {
		while (*p == ',' || *p == ' ') p++;
		if (!*p) break;
		uint32_t v = 0;
		bool hex = p[0] == '0' && (p[1] == 'x' || p[1] == 'X');
		if (hex) p += 2;
		const char *start = p;
		while (*p && *p != ',') {
			char c = *p;
			uint32_t d;
			if (c >= '0' && c <= '9') d = (uint32_t)(c - '0');
			else if (hex && c >= 'a' && c <= 'f') d = (uint32_t)(c - 'a' + 10);
			else if (hex && c >= 'A' && c <= 'F') d = (uint32_t)(c - 'A' + 10);
			else { v = 0xFFFF; break; }
			v = v * (hex ? 16 : 10) + d;
			if (v > 0xFFFF) break;
			p++;
		}
		while (*p && *p != ',') p++;
		if (p == start || v >= sizeof(haltGpeMask) * 8) continue;   // bad or out of range: skipped
		haltGpeMask[v / 8] |= (uint8_t)(1u << (v % 8));
		count++;
	}
	if (!count) {
		// A single number ("0x4d") is stored by PE_parse_boot_argn as a number,
		// not as text: take it that way when the text route didn't work (#39).
		uint64_t v = 0;
		if (PE_parse_boot_argn("s0ixhaltgpe", &v, sizeof(v)) && v < sizeof(haltGpeMask) * 8) {
			haltGpeMask[v / 8] |= (uint8_t)(1u << (v % 8));
			count = 1;
		}
	}
	if (!count) {
		snprintf(buf, sizeof(buf), "s0ixhaltgpe=%s: no valid GPE number, ignored (boot-args from: %s)", arg, s0ixBootArgSource);
	} else {
		snprintf(buf, sizeof(buf), "on (s0ixhaltgpe, boot-args from %s):", s0ixBootArgSource);
		n = strlen(buf);
		for (uint32_t i = 0; i < sizeof(haltGpeMask); i++)
			for (uint32_t b = 0; b < 8; b++)
				if (haltGpeMask[i] & (1u << b))
					snAdd(n, sizeof(buf), snprintf(buf + n, sizeof(buf) - n, " GPE 0x%x", i * 8 + b));
		snAdd(n, sizeof(buf), snprintf(buf + n, sizeof(buf) - n, ", armed for the Deep Idle halt only"));
		haltGpe = true;
	}
	setProperty("Halt GPEs", buf);
	LOG("%s", buf);
}

// Last thing before the halt (quiesce action). Interrupts are off: I/O only.
void S0ixStandby::haltGpeArm()
{
	for (uint32_t i = 0; i < sizeof(haltGpeArmed); i++) haltGpeArmed[i] = 0;
	if (!haltGpe || !gpe0EnPort || !gpe0StsPort || lastSleepType != kSleepTypeDeepIdle) return;
	for (uint32_t i = 0; i < gpe0Half && i < sizeof(haltGpeMask); i++) {
		if (!haltGpeMask[i]) continue;
		uint16_t en = (uint16_t)(gpe0EnPort + i);
		uint8_t v = inb(en);
		uint8_t m = (uint8_t)(haltGpeMask[i] & ~v);
		if (!m) continue;
		// A stale status bit would wake the CPU at once: clear it (write 1).
		outb((uint16_t)(gpe0StsPort + i), m);
		outb(en, (uint8_t)(v | m));
		haltGpeArmed[i] = m;
	}
}

// Active action, after the wake status was captured: the enable bits as
// macOS had them. The status bit stays, for macOS's own GPE handling.
void S0ixStandby::haltGpeRestore()
{
	if (!haltGpe || !gpe0EnPort) return;
	for (uint32_t i = 0; i < gpe0Half && i < sizeof(haltGpeArmed); i++) {
		if (!haltGpeArmed[i]) continue;
		uint16_t en = (uint16_t)(gpe0EnPort + i);
		outb(en, (uint8_t)(inb(en) & ~haltGpeArmed[i]));
	}
}

void S0ixStandby::publishHaltGpe()
{
	if (!haltGpe || !wakeInfoValid) return;
	char buf[200];
	size_t n = 0;
	buf[0] = 0;
	for (uint32_t i = 0; i < gpe0Half && i < sizeof(haltGpeMask); i++)
		for (uint32_t b = 0; b < 8; b++) {
			if (!(haltGpeMask[i] & (1u << b))) continue;
			bool armed = (haltGpeArmed[i] >> b) & 1;
			bool held = (gpe0EnAtWake[i] >> b) & 1;    // still enabled when the halt ended
			bool fired = (gpe0StsAtWake[i] >> b) & 1;
			snAdd(n, sizeof(buf), snprintf(buf + n, sizeof(buf) - n, "%sGPE 0x%x %s%s%s", n ? "; " : "", i * 8 + b,
			      armed ? "armed by s0ixhaltgpe" : "already armed by macOS",
			      armed && !held ? ", but cleared again before the halt ended" : "",
			      fired ? (held ? ", status set at wake (woke the halt)" : ", status set at wake (not armed then)")
			            : ", status clear at wake"));
		}
	if (!n) snprintf(buf, sizeof(buf), "none in the GPE0 block (%u GPEs)", gpe0Half * 8u);
	setProperty("Halt GPEs last sleep", buf);
}

void S0ixStandby::setupLidPoll()
{
	char m[16] = {};
	if (!s0ixBootArgString("s0ixlidpoll", m, sizeof(m))) return;
	if (!acpiNameOk(m)) {
		char b[80];
		snprintf(b, sizeof(b), "off: s0ixlidpoll=%s is not an ACPI method name (1-4 of A-Z 0-9 _)", m);
		setProperty("Lid poll", b);
		return;
	}
	strlcpy(lidMethod, m, sizeof(lidMethod));
	uint32_t ms = 1000;
	if (PE_parse_boot_argn("s0ixlidpollms", &ms, sizeof(ms))) {
		if (ms < 100) ms = 100;
		if (ms > 10000) ms = 10000;
	}
	lidPollMs = ms;
	if (!workLoop) return;
	lidTimer = IOTimerEventSource::timerEventSource(this, &S0ixStandby::lidTimerFired);
	if (lidTimer && workLoop->addEventSource(lidTimer) != kIOReturnSuccess) OSSafeReleaseNULL(lidTimer);
	if (!lidTimer) { setProperty("Lid poll", "off: timer failed"); return; }
	lidTimer->setTimeoutMS(20000);   // ACPI and the lid device settle after boot
	char b[96];
	snprintf(b, sizeof(b), "starting: %s on the lid (PNP0C0D) every %u ms while awake", lidMethod, lidPollMs);
	setProperty("Lid poll", b);
}

void S0ixStandby::lidTimerFired(OSObject *owner, IOTimerEventSource *sender)
{
	S0ixStandby *self = OSDynamicCast(S0ixStandby, owner);
	if (!self || self->lidPaused || self->lidStopped) return;
	char b[128];
	if (!self->lidDev) {
		const IORegistryPlane *plane = IORegistryEntry::getPlane("IOACPIPlane");
		IORegistryIterator *it = plane ? IORegistryIterator::iterateOver(plane, kIORegistryIterateRecursively) : nullptr;
		OSString *hid = OSString::withCString("PNP0C0D");
		while (it && hid) {
			IORegistryEntry *e = it->getNextObject();
			if (!e) break;
			IOACPIPlatformDevice *d = OSDynamicCast(IOACPIPlatformDevice, e);
			if (d && d->compareName(hid, nullptr)) { d->retain(); self->lidDev = d; break; }
		}
		OSSafeReleaseNULL(hid);
		if (it) it->release();
		if (!self->lidDev) {
			self->lidStopped = true;
			self->setProperty("Lid poll", "stopped: no lid device (_HID PNP0C0D) in the ACPI plane");
			return;
		}
		if (self->lidDev->validateObject(self->lidMethod) != kIOReturnSuccess) {
			self->lidStopped = true;
			snprintf(b, sizeof(b), "stopped: the lid %s has no %s (add it with your SSDT)",
			         self->lidDev->getName(), self->lidMethod);
			self->setProperty("Lid poll", b);
			return;
		}
	}
	IOReturn r = self->lidDev->evaluateObject(self->lidMethod);
	if (r == kIOReturnSuccess) {
		if (self->lidFailures || !self->lidRunning) {
			snprintf(b, sizeof(b), "running: %s.%s every %u ms while awake", self->lidDev->getName(), self->lidMethod,
			         self->lidPollMs);
			self->setProperty("Lid poll", b);
			self->lidRunning = true;
		}
		self->lidFailures = 0;
	} else if (++self->lidFailures >= 20) {
		self->lidStopped = true;
		snprintf(b, sizeof(b), "stopped: %s.%s failed 20 times in a row (0x%x)", self->lidDev->getName(),
		         self->lidMethod, r);
		self->setProperty("Lid poll", b);
		return;
	}
	sender->setTimeoutMS(self->lidPollMs);
}

// Sleep action: nothing evaluated while the system goes down or comes up.
void S0ixStandby::lidPollPause()
{
	if (!lidTimer) return;
	lidPaused = true;
	lidTimer->cancelTimeout();
}

// End of the wake action.
void S0ixStandby::lidPollResume()
{
	if (!lidTimer || lidStopped) return;
	lidPaused = false;
	lidTimer->setTimeoutMS(lidPollMs);
}
