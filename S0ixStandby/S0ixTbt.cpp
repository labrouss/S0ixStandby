// S0ixTbt.cpp — integrated Thunderbolt (Ice Lake and later) around Deep Idle.
//
// The integrated Thunderbolt controller (NHI) has no macOS driver on these
// machines. On the EliteBook 840 G8 the package stays at PC3 with a dock and
// at PC8 after unplugging it, until a reboot. The first guess was the
// controller's firmware connection manager, kept up by its FORCE_POWER bit
// (Linux, before s2idle with nothing connected, drivers/thunderbolt/
// nhi_ops.c icl_nhi_suspend: LC mailbox PREPARE_FOR_RESET, wait for DONE,
// clear FORCE_POWER; at resume FORCE_POWER again and wait for FW_READY).
// -s0ixtbtdiag showed the firmware already off after unplugging there.
//
// -s0ixtbtdiag  read only: the controller's vendor registers, D-state and the
//               Thunderbolt root ports' links at the sleep action and the wake.
// -s0ixtbtpm    the Linux sequence at the Deep Idle sleep action, only when no
//               Thunderbolt root port has a link (nothing connected); undone
//               first thing at the wake action. Does nothing for that sleep if
//               the firmware doesn't confirm.
// -s0ixtcssrtd3 experimental: the firmware's own Type-C Thunderbolt group
//               power resources (Intel TcssSsdt: TBT0 = DMA0 + root ports
//               0/1, TBT1 = DMA1 + root ports 2/3) _OFF at the Deep Idle
//               sleep action, only when no Thunderbolt root port has a link;
//               _ON first thing at the wake action. _OFF puts the DMA into
//               RTD3 and the root port links into L2/L3 (TG0F / TG1F), what
//               Windows / Linux do for an idle port through _PR0 / _PR3;
//               macOS has no ACPI power resource handling, so after a dock
//               session the links stay up (840 G8: PC8 until reboot).
//
// Controllers by Intel device ID (Linux icl_nhi_ops), root ports as the PCIe
// bridges at 00:07.x (the TCSS root ports from Ice Lake on). Everything here
// is config space on bus 0: no PCIe link is woken by it.
//
// 0.12.0, with -s0ixtbtdiag: also the IOM (the CPU's Type-C port manager)
// port status, read only, as Linux drivers/usb/typec/mux/intel_pmc_mux.c:
// the IOM ACPI device's first memory resource, one 32-bit register per
// Type-C port (at most 4) at a per-platform offset. Bit 31 connected, bits
// 9:6 activity (USB / DP / TBT / alt mode), bits 13:12 HPD, bit 14 HPD from
// TBT, bit 10 UFP. Shows whether a port still reports an activity after the
// dock is unplugged (EliteBook 840 G8: PC8 after a dock session until reboot).
// Firmware without an IOM device (HP EliteBook 840 G8) has it in Intel's
// TcssSsdt instead: methods IOMA (REGBAR) and PIDS (IOM offset) on the PCI
// root, IOM +0x40 TD3C (bit 15, "TCSS in D3cold" request), TACK (bit 16),
// DPOF (bit 17), and a power resource D3C whose _OFF (TCOF) puts the TCSS
// into D3cold and whose _ON (TCON) takes it out. macOS has no ACPI power
// resource handling, so nobody calls D3C._OFF. Read here: TD3C / TACK / DPOF
// at the sleep action and the wake, D3C._STA awake (evaluated only from the
// timer, never in the platform actions).

#include "S0ixStandby.hpp"
#include <IOKit/IOLib.h>
#include <IOKit/pci/IOPCIDevice.h>
#include <IOKit/acpi/IOACPIPlatformDevice.h>
#include <pexpert/pexpert.h>

#define LOG(fmt, ...)  s0ixLog(fmt, ##__VA_ARGS__)

static const uint32_t kSleepTypeDeepIdle = 7;

static bool tbtBootArg(const char *name)
{
	int dummy = 0;
	return PE_parse_boot_argn(name, &dummy, sizeof(dummy));
}

// Vendor-specific config registers (Linux nhi_regs.h)
static const uint8_t kVsCap9  = 0xC8;   // bit 31 FW_READY
static const uint8_t kVsCap18 = 0xEC;   // bit 0 mailbox DONE
static const uint8_t kVsCap19 = 0xF0;   // bit 0 VALID, bits 7:1 command
static const uint8_t kVsCap22 = 0xFC;   // bit 1 FORCE_POWER, bits 31:24 DMA delay
static const uint32_t kFwReady = 1u << 31, kMbxDone = 1u << 0, kMbxValid = 1u << 0, kForcePower = 1u << 1;
static const uint32_t kLcPrepareForReset = 0x21;

static inline void snAdd(size_t &n, size_t cap, int r)
{
	if (r <= 0 || cap == 0 || n >= cap) return;
	size_t add = (size_t)r;
	n = (add < cap - n) ? (n + add) : (cap - 1);
}

static uint32_t iomCtlRead(IOMemoryMap *m);

bool s0ixIsTbtNhi(uint16_t did)
{
	switch (did) {
	case 0x8A17: case 0x8A0D:            // Ice Lake
	case 0x9A1B: case 0x9A1D:            // Tiger Lake-LP
	case 0x9A1F: case 0x9A21:            // Tiger Lake-H
	case 0x463E: case 0x466D:            // Alder Lake
	case 0xA73E: case 0xA76D:            // Raptor Lake
	case 0x7EB2: case 0x7EC2: case 0x7EC3:   // Meteor Lake
		return true;
	default:
		return false;
	}
}

void S0ixStandby::setupTbt()
{
	tbtDiag = tbtBootArg("-s0ixtbtdiag");
	tbtPm = tbtBootArg("-s0ixtbtpm");
	tcssRtd3 = tbtBootArg("-s0ixtcssrtd3");
	if (tcssRtd3) setProperty("TCSS RTD3", "on (-s0ixtcssrtd3): looking for the TBT0 / TBT1 power resources");
	if (!tbtDiag && !tbtPm) return;
	// At start the PCI functions aren't registered yet (getMatchingServices
	// finds none): the search runs from the setup timer (tbtFind).
	setProperty("TBT", tbtPm ? "on (-s0ixtbtpm): looking for the Thunderbolt controller"
	                         : "read only (-s0ixtbtdiag): looking for the Thunderbolt controller");
}

void S0ixStandby::tbtFind()
{
	if (tbtSearched) return;
	OSDictionary *match = serviceMatching("IOPCIDevice");
	OSIterator *it = match ? getMatchingServices(match) : nullptr;
	OSSafeReleaseNULL(match);
	if (!it) return;   // nothing registered yet: the next timer tick tries again
	tbtSearched = true;
	while (OSObject *o = it->getNextObject()) {
		IOPCIDevice *dev = OSDynamicCast(IOPCIDevice, o);
		if (!dev || dev->getBusNumber() != 0) continue;
		uint32_t id = dev->configRead32(kIOPCIConfigVendorID);
		if ((id & 0xFFFF) != 0x8086) continue;
		uint16_t did = (uint16_t)(id >> 16);
		uint32_t cls = dev->configRead32(kIOPCIConfigClassCode) >> 8;
		if (s0ixIsTbtNhi(did) && tbtNhiCount < kMaxTbt) {
			if (dev->getClient()) continue;   // a driver owns it: leave alone
			UInt8 pm = 0;
			dev->findPCICapability(kIOPCIPowerManagementCapability, &pm);
			dev->retain();
			tbtNhi[tbtNhiCount].dev = dev;
			tbtNhi[tbtNhiCount].pmCap = pm;
			tbtNhi[tbtNhiCount].did = did;
			tbtNhi[tbtNhiCount].slot = (uint8_t)((dev->getDeviceNumber() << 3) | dev->getFunctionNumber());
			tbtNhiCount++;
		} else if (dev->getDeviceNumber() == 7 && (cls >> 8) == 0x0604 && tbtRpCount < kMaxTbt) {
			UInt8 pcie = 0;
			if (!dev->findPCICapability(kIOPCIPCIExpressCapability, &pcie) || !pcie) continue;
			dev->retain();
			tbtRp[tbtRpCount].dev = dev;
			tbtRp[tbtRpCount].pcieCap = pcie;
			tbtRp[tbtRpCount].did = did;
			tbtRp[tbtRpCount].slot = (uint8_t)((dev->getDeviceNumber() << 3) | dev->getFunctionNumber());
			tbtRpCount++;
		}
	}
	it->release();
	char b[200];
	if (!tbtNhiCount) {
		snprintf(b, sizeof(b), "%s on, but no unbound Intel Thunderbolt controller (NHI) on bus 0", tbtPm ? "-s0ixtbtpm" : "-s0ixtbtdiag");
		tbtPm = false;
	} else {
		size_t n = 0;
		snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, "%s:", tbtPm ? "on (-s0ixtbtpm)" : "read only (-s0ixtbtdiag)"));
		for (uint32_t i = 0; i < tbtNhiCount; i++)
			snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, " NHI 00:%02x.%x %04x", tbtNhi[i].slot >> 3, tbtNhi[i].slot & 7, tbtNhi[i].did));
		snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, ";%s root ports", tbtRpCount ? "" : " no"));
		for (uint32_t i = 0; i < tbtRpCount; i++)
			snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, " 00:%02x.%x", tbtRp[i].slot >> 3, tbtRp[i].slot & 7));
	}
	setProperty("TBT", b);
	LOG("TBT %s", b);
	if (tbtDiag) iomFind();
	if (tcssRtd3) tcssFind();
}

// A Thunderbolt root port with something behind it: link up (DLLLA) or a
// device present in the slot.
bool S0ixStandby::tbtConnected()
{
	for (uint32_t i = 0; i < tbtRpCount; i++) {
		IOPCIDevice *d = tbtRp[i].dev;
		uint16_t lnksta = d->configRead16(tbtRp[i].pcieCap + 0x12);
		uint16_t sltsta = d->configRead16(tbtRp[i].pcieCap + 0x1A);
		if (lnksta != 0xFFFF && ((lnksta >> 13) & 1)) return true;
		if (sltsta != 0xFFFF && ((sltsta >> 6) & 1)) return true;
	}
	return false;
}

void S0ixStandby::tbtSnap(TbtSnap &s)
{
	s.valid = true;
	s.connected = tbtConnected();
	for (uint32_t i = 0; i < tbtNhiCount && i < kMaxTbt; i++) {
		IOPCIDevice *d = tbtNhi[i].dev;
		s.cap9[i] = d->configRead32(kVsCap9);
		s.cap22[i] = d->configRead32(kVsCap22);
		s.pmcsr[i] = tbtNhi[i].pmCap ? d->configRead16(tbtNhi[i].pmCap + 4) : 0xFFFF;
	}
	for (uint32_t i = 0; i < tbtRpCount && i < kMaxTbt; i++)
		s.lnksta[i] = tbtRp[i].dev->configRead16(tbtRp[i].pcieCap + 0x12);
	iomRead(s.iom);
	s.iomCtl = iomCtlRead(iomMap);
}

// ---------------------------------------------------------------------------
// IOM port status (read only)
// ---------------------------------------------------------------------------
// Linux iom_acpi_ids: HID, offset of the port status registers, register size
struct IomId { const char *hid; uint32_t off, stride; };
static const IomId kIomIds[] = {
	{"INTC1072", 0x560, 4},   // Tiger Lake
	{"INTC1079", 0x160, 4},   // Alder Lake
	{"INTC107A", 0x160, 4},   // Meteor Lake
	{"INTC10EA", 0x150, 8},   // Lunar Lake (64-bit: the low 32 bits are read)
};

void S0ixStandby::iomFind()
{
	if (iomSearched) return;
	iomSearched = true;
	const IORegistryPlane *plane = IORegistryEntry::getPlane("IOACPIPlane");
	IORegistryIterator *it = plane ? IORegistryIterator::iterateOver(plane, kIORegistryIterateRecursively) : nullptr;
	IOACPIPlatformDevice *dev = nullptr;
	const IomId *id = nullptr;
	while (it && !dev) {
		IORegistryEntry *e = it->getNextObject();
		if (!e) break;
		IOACPIPlatformDevice *d = OSDynamicCast(IOACPIPlatformDevice, e);
		if (!d) continue;
		for (const IomId &c : kIomIds) {
			OSString *hid = OSString::withCString(c.hid);
			bool m = hid && d->compareName(hid, nullptr);
			OSSafeReleaseNULL(hid);
			if (m) { dev = d; id = &c; break; }
		}
	}
	if (it) it->release();
	char b[200];
	if (dev) {
		IODeviceMemory *mem = dev->getDeviceMemoryWithIndex(0);
		uint64_t need = (uint64_t)id->off + (uint64_t)id->stride * kMaxTbt;
		if (!mem || mem->getLength() < need) {
			snprintf(b, sizeof(b), "%s found, but %s", id->hid, mem ? "its memory resource is too short" : "it has no memory resource");
			setProperty("TBT IOM", b);
			return;
		}
		iomMap = mem->map(kIOMapInhibitCache);
		iomOff = id->off;
		iomStride = id->stride;
		iomBase = mem->getPhysicalAddress();
		snprintf(iomHow, sizeof(iomHow), "%s (port status +0x%x)", id->hid, iomOff);
	} else {
		// No IOM device: Intel's TcssSsdt has IOMA (REGBAR) + PIDS (IOM offset)
		// as methods of the PCI root. Evaluated here, awake.
		it = plane ? IORegistryIterator::iterateOver(plane, kIORegistryIterateRecursively) : nullptr;
		while (it && !tcssDev) {
			IORegistryEntry *e = it->getNextObject();
			if (!e) break;
			IOACPIPlatformDevice *d = OSDynamicCast(IOACPIPlatformDevice, e);
			if (d && d->validateObject("IOMA") == kIOReturnSuccess && d->validateObject("PIDS") == kIOReturnSuccess) {
				d->retain();
				tcssDev = d;
			}
		}
		if (it) it->release();
		if (!tcssDev) {
			setProperty("TBT IOM", "no IOM device (INTC1072 / INTC1079 / INTC107A / INTC10EA) and no IOMA / PIDS methods (TcssSsdt) in ACPI");
			return;
		}
		UInt32 ioma = 0, pids = 0;
		OSObject *r = nullptr;
		uint64_t ioma64 = 0;
		// IOMA returns a 64-bit REGBAR: evaluate as an object to keep all bits
		if (tcssDev->evaluateObject("IOMA", &r) == kIOReturnSuccess) {
			if (OSNumber *n = OSDynamicCast(OSNumber, r)) ioma64 = n->unsigned64BitValue();
		} else if (tcssDev->evaluateInteger("IOMA", &ioma) == kIOReturnSuccess) ioma64 = ioma;
		OSSafeReleaseNULL(r);
		if (tcssDev->evaluateInteger("PIDS", &pids) != kIOReturnSuccess) pids = 0;
		if (!ioma64 || !pids || (ioma64 & 0xFFF)) {
			snprintf(b, sizeof(b), "IOMA / PIDS (TcssSsdt) found, but unusable: IOMA 0x%llx PIDS 0x%x", (unsigned long long)ioma64, (unsigned)pids);
			setProperty("TBT IOM", b);
			return;
		}
		iomBase = ioma64 + pids;
		IOMemoryDescriptor *md = IOMemoryDescriptor::withPhysicalAddress((IOPhysicalAddress)iomBase, 0x1000, kIODirectionInOut);
		if (md) { iomMap = md->map(kIOMapInhibitCache); md->release(); }
		// Port status offset by CPU (Linux iom_acpi_ids): Tiger Lake 0x560,
		// Alder / Raptor / Meteor Lake 0x160; other CPUs: control register only.
		switch (cpuModel) {
		case 0x8C: case 0x8D: iomOff = 0x560; break;
		case 0x97: case 0x9A: case 0xB7: case 0xBA: case 0xBF: case 0xAA: case 0xAC: iomOff = 0x160; break;
		default: iomOff = 0; break;
		}
		iomStride = 4;
		if (iomOff) snprintf(iomHow, sizeof(iomHow), "TcssSsdt IOMA+PIDS (port status +0x%x)", iomOff);
		else snprintf(iomHow, sizeof(iomHow), "TcssSsdt IOMA+PIDS (no port status map)");
	}
	if (!iomMap) {
		snprintf(b, sizeof(b), "%s: can't map 0x%llx", iomHow, (unsigned long long)iomBase);
		setProperty("TBT IOM", b);
		return;
	}
	iomPublishAwake("awake at start");
}

void S0ixStandby::iomRead(uint32_t out[kMaxTbt])
{
	for (uint32_t p = 0; p < kMaxTbt; p++) out[p] = 0xFFFFFFFF;
	if (!iomMap || !iomOff) return;
	volatile uint8_t *base = (volatile uint8_t *)iomMap->getVirtualAddress();
	for (uint32_t p = 0; p < kMaxTbt; p++)
		out[p] = *(volatile uint32_t *)(base + iomOff + p * iomStride);
}

static uint32_t iomCtlRead(IOMemoryMap *m)
{
	if (!m) return 0xFFFFFFFF;
	return *(volatile uint32_t *)((volatile uint8_t *)m->getVirtualAddress() + 0x40);
}

static void iomCtlDecode(uint32_t v, char *o, size_t cap)
{
	if (v == 0xFFFFFFFF) { snprintf(o, cap, "IOM ctl ?"); return; }
	snprintf(o, cap, "TCSS D3cold req (TD3C) %u, TACK %u, DPOF %u", (v >> 15) & 1, (v >> 16) & 1, (v >> 17) & 1);
}

// Awake, from a timer: TD3C etc. and the power resource's own status.
void S0ixStandby::iomPublishAwake(const char *when)
{
	if (!iomMap) return;
	char c[80], b[320];
	iomCtlDecode(iomCtlRead(iomMap), c, sizeof(c));
	char d3c[24] = "";
	if (tcssDev) {
		UInt32 st = 0;
		if (tcssDev->evaluateInteger("D3C_._STA", &st) == kIOReturnSuccess) snprintf(d3c, sizeof(d3c), ", D3C._STA %u", (unsigned)st);
		else snprintf(d3c, sizeof(d3c), ", no D3C._STA");
	}
	snprintf(b, sizeof(b), "%s at 0x%llx; %s: %s%s", iomHow, (unsigned long long)iomBase, when, c, d3c);
	setProperty("TBT IOM", b);
	LOG("TBT IOM %s", b);
}

static void iomDecode(uint32_t v, char *o, size_t cap)
{
	if (v == 0xFFFFFFFF) { snprintf(o, cap, "?"); return; }
	const char *act;
	char tmp[8];
	switch ((v >> 6) & 0xF) {
	case 0x0: act = "idle"; break;
	case 0x3: act = "USB"; break;
	case 0x4: act = "safe mode"; break;
	case 0x5: act = "DP"; break;
	case 0x6: act = "DP+USB"; break;
	case 0x7: act = "TBT"; break;
	case 0xC: act = "alt USB"; break;
	case 0xD: act = "alt TBT+USB"; break;
	default: snprintf(tmp, sizeof(tmp), "act %x", (v >> 6) & 0xF); act = tmp; break;
	}
	snprintf(o, cap, "%s%s%s%s%s (0x%08x)", (v >> 31) & 1 ? "connected " : "", act,
	         ((v >> 12) & 1) ? " HPD" : "", ((v >> 14) & 1) ? " HPD-TBT" : "", ((v >> 10) & 1) ? " UFP" : "", v);
}

// Deep Idle sleep action. Diag: snapshot. -s0ixtbtpm: the Linux sequence when
// nothing is connected and the firmware is held up.
void S0ixStandby::tbtSleep()
{
	tbtAtSleep.valid = tbtAfterSleep.valid = tbtAtWake.valid = tbtAfterWake.valid = false;
	for (uint32_t i = 0; i < kMaxTbt; i++) { tbtReleased[i] = false; tbtNote[i] = nullptr; }
	tcssValid = false;
	if (lastSleepType != kSleepTypeDeepIdle) return;
	if (tcssRtd3) tcssSleep();
	if (!tbtNhiCount || (!tbtDiag && !tbtPm)) return;
	tbtSnap(tbtAtSleep);
	if (!tbtPm) return;
	for (uint32_t i = 0; i < tbtNhiCount; i++) {
		IOPCIDevice *d = tbtNhi[i].dev;
		uint32_t c22 = d->configRead32(kVsCap22);
		if (tbtAtSleep.connected) { tbtNote[i] = "device connected: left alone"; continue; }
		if (c22 == 0xFFFFFFFF) { tbtNote[i] = "config unreadable"; continue; }
		if (!(c22 & kForcePower)) { tbtNote[i] = "FORCE_POWER already off"; continue; }
		// LC mailbox: PREPARE_FOR_RESET, wait for DONE (500 ms), clear VALID
		d->configWrite32(kVsCap19, ((kLcPrepareForReset << 1) & 0xFE) | kMbxValid);
		bool done = false;
		for (int t = 0; t < 500 && !done; t++) {
			if (d->configRead32(kVsCap18) & kMbxDone) done = true;
			else IODelay(1000);
		}
		d->configWrite32(kVsCap19, 0);
		if (!done) { tbtNote[i] = "mailbox PREPARE_FOR_RESET not confirmed in 500 ms: left powered"; continue; }
		d->configWrite32(kVsCap22, c22 & ~kForcePower);
		tbtReleased[i] = true;
		tbtNote[i] = "mailbox done, FORCE_POWER cleared";
	}
	tbtSnap(tbtAfterSleep);
}

// First thing at the wake action: FORCE_POWER back on where it was cleared
// (DMA delay 0x22 as Linux), so the firmware runs again for a dock plugged in
// later. FW_READY is checked at the publish timer, not waited for here.
void S0ixStandby::tbtWake()
{
	if (tcssRtd3) tcssWake();
	if (!tbtNhiCount || (!tbtDiag && !tbtPm) || !tbtAtSleep.valid) return;
	tbtSnap(tbtAtWake);
	for (uint32_t i = 0; i < tbtNhiCount; i++) {
		if (!tbtReleased[i]) continue;
		IOPCIDevice *d = tbtNhi[i].dev;
		uint32_t c22 = d->configRead32(kVsCap22);
		c22 &= ~(0xFFu << 24);
		c22 |= (0x22u << 24) | kForcePower;
		d->configWrite32(kVsCap22, c22);
	}
	tbtAfterWake.valid = false;
}

// Publish timer after a wake: FW_READY once more (up to ~1 s), then the report.
void S0ixStandby::tbtPublish()
{
	if (tcssRtd3) tcssPublish();
	if (!tbtNhiCount || !tbtAtSleep.valid) return;
	bool any = false;
	for (uint32_t i = 0; i < tbtNhiCount; i++) any |= tbtReleased[i];
	if (any) {
		for (int t = 0; t < 350; t++) {
			bool ready = true;
			for (uint32_t i = 0; i < tbtNhiCount; i++)
				if (tbtReleased[i] && !(tbtNhi[i].dev->configRead32(kVsCap9) & kFwReady)) ready = false;
			if (ready) break;
			IOSleep(3);
		}
	}
	tbtSnap(tbtAfterWake);
	static char buf[1800];
	size_t n = 0;
	auto line = [&](const char *what, const TbtSnap &s) {
		if (!s.valid) return;
		snAdd(n, sizeof(buf), snprintf(buf + n, sizeof(buf) - n, "%s%s: %s", n ? "; " : "", what,
		      s.connected ? "connected" : "nothing connected"));
		for (uint32_t i = 0; i < tbtNhiCount; i++)
			snAdd(n, sizeof(buf), snprintf(buf + n, sizeof(buf) - n, ", NHI %02x.%x D%u FW_READY %u FORCE_POWER %u",
			      tbtNhi[i].slot >> 3, tbtNhi[i].slot & 7, s.pmcsr[i] == 0xFFFF ? 9u : (unsigned)(s.pmcsr[i] & 3),
			      (unsigned)((s.cap9[i] >> 31) & 1), (unsigned)((s.cap22[i] >> 1) & 1)));
		for (uint32_t i = 0; i < tbtRpCount; i++)
			snAdd(n, sizeof(buf), snprintf(buf + n, sizeof(buf) - n, ", RP %02x.%x link %s", tbtRp[i].slot >> 3,
			      tbtRp[i].slot & 7, s.lnksta[i] == 0xFFFF ? "?" : ((s.lnksta[i] >> 13) & 1) ? "up" : "down"));
		if (iomMap) {
			char c[80];
			iomCtlDecode(s.iomCtl, c, sizeof(c));
			snAdd(n, sizeof(buf), snprintf(buf + n, sizeof(buf) - n, ", %s", c));
		}
		if (iomMap && iomOff)
			for (uint32_t p = 0; p < kMaxTbt; p++) {
				char d[64];
				iomDecode(s.iom[p], d, sizeof(d));
				snAdd(n, sizeof(buf), snprintf(buf + n, sizeof(buf) - n, ", IOM p%u %s", p, d));
			}
	};
	line("sleep", tbtAtSleep);
	if (tbtPm) line("after release", tbtAfterSleep);
	line("wake", tbtAtWake);
	line("after wake", tbtAfterWake);
	if (tbtPm)
		for (uint32_t i = 0; i < tbtNhiCount; i++)
			if (tbtNote[i])
				snAdd(n, sizeof(buf), snprintf(buf + n, sizeof(buf) - n, "; NHI %02x.%x: %s", tbtNhi[i].slot >> 3,
				      tbtNhi[i].slot & 7, tbtNote[i]));
	setProperty("TBT last sleep", buf);
	iomPublishAwake("awake after the last wake");
	LOG("TBT last sleep: %s", buf);
	tbtAtSleep.valid = false;
}

void S0ixStandby::releaseTbt()
{
	for (uint32_t i = 0; i < tbtNhiCount; i++) OSSafeReleaseNULL(tbtNhi[i].dev);
	for (uint32_t i = 0; i < tbtRpCount; i++) OSSafeReleaseNULL(tbtRp[i].dev);
	tbtNhiCount = tbtRpCount = 0;
	OSSafeReleaseNULL(iomMap);
	OSSafeReleaseNULL(tcssDev);
	OSSafeReleaseNULL(tcssPrDev);
}

// ---------------------------------------------------------------------------
// -s0ixtcssrtd3
// ---------------------------------------------------------------------------
static const char *const kTcssOff[2] = {"TBT0._OFF", "TBT1._OFF"};
static const char *const kTcssOn[2]  = {"TBT0._ON_", "TBT1._ON_"};
static const char *const kTcssSta[2] = {"TBT0._STA", "TBT1._STA"};

// _STA of TBTn returns TDMn.STAT (TcssSsdt); if _STA can't be evaluated,
// that object is read directly. Last IOReturn kept for the report.
static const char *const kTcssStat[2] = {"TDM0.STAT", "TDM1.STAT"};
static IOReturn gTcssStaRet = kIOReturnSuccess;
static bool gTcssStaFallback = false;

static int8_t tcssStaOne(IOACPIPlatformDevice *d, const char *m, IOReturn *ret)
{
	OSObject *o = nullptr;
	IOReturn r = d->evaluateObject(m, &o);
	if (ret) *ret = r;
	int8_t v = -1;
	if (r == kIOReturnSuccess)
		if (OSNumber *n = OSDynamicCast(OSNumber, o)) v = (int8_t)(n->unsigned32BitValue() & 1);
	OSSafeReleaseNULL(o);
	return v;
}

static int8_t tcssSta(IOACPIPlatformDevice *d, uint32_t g)
{
	IOReturn r;
	int8_t v = tcssStaOne(d, kTcssSta[g], &r);
	gTcssStaRet = r;
	if (v < 0) {
		v = tcssStaOne(d, kTcssStat[g], nullptr);
		if (v >= 0) gTcssStaFallback = true;
	}
	return v;
}

// Setup timer: the ACPI device that holds TBT0 / TBT1 (the PCI root in TcssSsdt)
void S0ixStandby::tcssFind()
{
	const IORegistryPlane *plane = IORegistryEntry::getPlane("IOACPIPlane");
	IORegistryIterator *it = plane ? IORegistryIterator::iterateOver(plane, kIORegistryIterateRecursively) : nullptr;
	while (it && !tcssPrDev) {
		IORegistryEntry *e = it->getNextObject();
		if (!e) break;
		IOACPIPlatformDevice *d = OSDynamicCast(IOACPIPlatformDevice, e);
		if (!d) continue;
		bool any = false;
		for (uint32_t g = 0; g < kTcssGroups; g++)
			if (d->validateObject(kTcssOff[g]) == kIOReturnSuccess && d->validateObject(kTcssOn[g]) == kIOReturnSuccess &&
			    d->validateObject(kTcssSta[g]) == kIOReturnSuccess) any = true;
		if (any) { d->retain(); tcssPrDev = d; }
	}
	if (it) it->release();
	char b[200];
	if (!tcssPrDev) {
		tcssRtd3 = false;
		setProperty("TCSS RTD3", "-s0ixtcssrtd3 on, but no TBT0 / TBT1 power resource (_ON / _OFF / _STA) in ACPI: off");
		return;
	}
	if (!tbtRpCount) {
		tcssRtd3 = false;
		setProperty("TCSS RTD3", "-s0ixtcssrtd3 on, but no Thunderbolt root port (00:07.x) to tell whether something is connected: off");
		return;
	}
	size_t n = 0;
	snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, "on (-s0ixtcssrtd3): %s", tcssPrDev->getName()));
	for (uint32_t g = 0; g < kTcssGroups; g++) {
		tcssHave[g] = tcssPrDev->validateObject(kTcssOff[g]) == kIOReturnSuccess &&
		              tcssPrDev->validateObject(kTcssOn[g]) == kIOReturnSuccess &&
		              tcssPrDev->validateObject(kTcssSta[g]) == kIOReturnSuccess;
		if (!tcssHave[g]) continue;
		gTcssStaFallback = false;
		int8_t st = tcssSta(tcssPrDev, g);
		if (gTcssStaRet == kIOReturnSuccess)
			snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, ", TBT%u (_STA %d)", g, st));
		else
			snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, ", TBT%u (_STA error 0x%x, %s %d)", g, (unsigned)gTcssStaRet,
			      gTcssStaFallback ? kTcssStat[g] : "no fallback", st));
	}
	setProperty("TCSS RTD3", b);
	LOG("TCSS RTD3 %s", b);
}

// Deep Idle sleep action, after the drivers have slept.
void S0ixStandby::tcssSleep()
{
	for (uint32_t g = 0; g < kTcssGroups; g++) {
		tcssOff[g] = false;
		tcssStaBefore[g] = tcssStaAfterOff[g] = tcssStaAfterOn[g] = -1;
		tcssRetOff[g] = tcssRetOn[g] = kIOReturnSuccess;
	}
	tcssNote = nullptr;
	if (!tcssPrDev) return;
	tcssValid = true;
	if (tbtConnected()) { tcssNote = "something connected: left alone"; return; }
	for (uint32_t g = 0; g < kTcssGroups; g++) {
		if (!tcssHave[g]) continue;
		tcssStaBefore[g] = tcssSta(tcssPrDev, g);
		if (tcssStaBefore[g] != 1) continue;   // already off (or unknown): nothing to undo
		OSObject *r = nullptr;
		tcssRetOff[g] = tcssPrDev->evaluateObject(kTcssOff[g], &r);
		OSSafeReleaseNULL(r);
		tcssStaAfterOff[g] = tcssSta(tcssPrDev, g);
		// _ON at wake only where _OFF ran and the group went off
		tcssOff[g] = (tcssRetOff[g] == kIOReturnSuccess && tcssStaAfterOff[g] == 0);
	}
}

// First at the wake action: back on, as Windows / Linux would at D0.
void S0ixStandby::tcssWake()
{
	if (!tcssPrDev || !tcssValid) return;
	for (uint32_t g = 0; g < kTcssGroups; g++) {
		if (!tcssOff[g]) continue;
		OSObject *r = nullptr;
		tcssRetOn[g] = tcssPrDev->evaluateObject(kTcssOn[g], &r);
		OSSafeReleaseNULL(r);
		tcssStaAfterOn[g] = tcssSta(tcssPrDev, g);
	}
}

void S0ixStandby::tcssPublish()
{
	if (!tcssValid) return;
	tcssValid = false;
	char b[320];
	size_t n = 0;
	if (tcssNote) snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, "%s", tcssNote));
	for (uint32_t g = 0; g < kTcssGroups && !tcssNote; g++) {
		if (!tcssHave[g]) continue;
		snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, "%sTBT%u _STA %d", n ? "; " : "", g, tcssStaBefore[g]));
		if (tcssStaBefore[g] != 1) { snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, " (left alone)")); continue; }
		snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, ", _OFF 0x%x -> _STA %d", (unsigned)tcssRetOff[g], tcssStaAfterOff[g]));
		if (tcssOff[g])
			snAdd(n, sizeof(b), snprintf(b + n, sizeof(b) - n, ", wake _ON 0x%x -> _STA %d", (unsigned)tcssRetOn[g], tcssStaAfterOn[g]));
	}
	setProperty("TCSS RTD3 last sleep", b);
	LOG("TCSS RTD3 last sleep: %s", b);
}
