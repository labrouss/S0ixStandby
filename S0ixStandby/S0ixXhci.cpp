// -s0ixtbtdiag: the Type-C (TCSS) xHCI, read only.
//
// The USB controller in the CPU's Type-C subsystem (class 0C0330 on the same
// PCI device as a Thunderbolt NHI, 00:0d.0 from Ice Lake on). It carries a
// dock's USB and stays registered after the dock is unplugged. The snapshot
// is taken at the first setup check (normally before any dock use), at each
// Deep Idle sleep action and awake after each wake, so a fresh boot and a
// sleep after a dock session can be compared in one boot.
//
// Read: the D-state (PMCSR) and memory decode from config space; with the
// controller in D0 and decode on, the xHCI capability length and port count
// (HCSPARAMS1), USBCMD / USBSTS, and every PORTSC (xHCI 1.2, 5.4.8): connect
// status, enabled, power, link state, the change bits a driver acknowledges
// and the wake enables. Nothing is written: in any other D-state only the
// D-state is reported, and the controller is never brought to D0 for it.

#include "S0ixStandby.hpp"
#include <IOKit/IOLib.h>
#include <IOKit/pci/IOPCIDevice.h>

#define LOG(fmt, ...)  s0ixLog(fmt, ##__VA_ARGS__)

static inline void snAdd(size_t &n, size_t cap, int r)
{
	if (r <= 0 || cap == 0 || n >= cap) return;
	size_t add = (size_t)r;
	n = (add < cap - n) ? (n + add) : (cap - 1);
}

static const uint32_t kXhciMaxPorts = 16;

// PORTSC bits 8:5, port link state.
static const char *xhciPls(uint32_t pls)
{
	static const char *const k[16] = {"U0", "U1", "U2", "U3", "Disabled", "RxDetect", "Inactive", "Polling",
	                                  "Recovery", "HotReset", "Compliance", "Test", "pls12", "pls13", "pls14", "Resume"};
	return k[pls & 15];
}

// Map BAR0 once, awake (never from the sleep action).
void S0ixStandby::xhciSetup()
{
	if (!tcssXhci || xhciMapTried) return;
	xhciMapTried = true;
	UInt8 pm = 0;
	if (tcssXhci->findPCICapability(kIOPCIPowerManagementCapability, &pm) && pm) xhciPm = pm;
	if (IODeviceMemory *mem = tcssXhci->getDeviceMemoryWithIndex(0)) xhciMap = mem->map(kIOMapInhibitCache);
	tbtDriverName(tcssXhci, xhciDriver, sizeof(xhciDriver));
}

void S0ixStandby::xhciSnap(char *b, size_t cap)
{
	size_t n = 0;
	b[0] = 0;
	if (!tcssXhci) { snprintf(b, cap, "no TCSS xHCI"); return; }
	uint16_t pmcsr = xhciPm ? tcssXhci->configRead16((UInt8)(xhciPm + 4)) : 0xFFFF;
	uint16_t cmd = tcssXhci->configRead16(kIOPCIConfigCommand);
	if (pmcsr == 0xFFFF) { snprintf(b, cap, "config unreadable"); return; }
	snAdd(n, cap, snprintf(b + n, cap - n, "D%u (PMCSR 0x%04x%s)", pmcsr & 3, pmcsr, (pmcsr & 0x8000) ? " PME" : ""));
	if (pmcsr & 3) { snAdd(n, cap, snprintf(b + n, cap - n, ", registers not read outside D0")); return; }
	if (!(cmd & 2)) { snAdd(n, cap, snprintf(b + n, cap - n, ", memory decode off: not read")); return; }
	if (!xhciMap) { snAdd(n, cap, snprintf(b + n, cap - n, ", BAR0 not mapped")); return; }
	volatile uint8_t *base = (volatile uint8_t *)xhciMap->getVirtualAddress();
	uint64_t len = xhciMap->getLength();
	uint32_t cap0 = base ? *(volatile uint32_t *)base : 0xFFFFFFFF;
	uint32_t hcs1 = base ? *(volatile uint32_t *)(base + 4) : 0xFFFFFFFF;
	uint32_t capLen = cap0 & 0xFF, ports = hcs1 >> 24;
	if (ports > kXhciMaxPorts) ports = kXhciMaxPorts;
	if (cap0 == 0xFFFFFFFF || capLen < 0x20 || (uint64_t)capLen + 0x400 + 0x10 * ports > len) {
		snAdd(n, cap, snprintf(b + n, cap - n, ", registers unreadable (0x%08x)", cap0));
		return;
	}
	volatile uint8_t *op = base + capLen;
	uint32_t usbcmd = *(volatile uint32_t *)op, usbsts = *(volatile uint32_t *)(op + 4);
	snAdd(n, cap, snprintf(b + n, cap - n, ", USBCMD 0x%x (%s), USBSTS 0x%x%s%s; %u ports:", usbcmd,
	      (usbcmd & 1) ? "run" : "stop", usbsts, (usbsts & 1) ? " halted" : "", (usbsts & 0x10) ? " port-change" : "", ports));
	for (uint32_t i = 0; i < ports; i++) {
		uint32_t v = *(volatile uint32_t *)(op + 0x400 + 0x10 * i);
		snAdd(n, cap, snprintf(b + n, cap - n, " p%u 0x%08x %s%s%s%s%s", i + 1, v, xhciPls(v >> 5),
		      (v & 1) ? " CCS" : "", (v & 2) ? " PED" : "", (v & 0x200) ? "" : " no-PP",
		      (v & 0x00FE0000) ? " chg" : ""));
		if (i + 1 < ports) snAdd(n, cap, snprintf(b + n, cap - n, ","));
	}
}

// At the first setup check (tbtFind), awake.
void S0ixStandby::xhciBootSnap()
{
	if (!tbtDiag || !tcssXhci) return;
	xhciSetup();
	xhciSnap(xhciBoot, sizeof(xhciBoot));
	xhciPublish(false);
}

// Deep Idle sleep action: config reads and MMIO reads only.
void S0ixStandby::xhciSleepSnap()
{
	if (!tbtDiag || !tcssXhci) return;
	xhciSnap(xhciSleep, sizeof(xhciSleep));
}

// After a wake (and at the boot snapshot): the awake state, then publish.
void S0ixStandby::xhciPublish(bool awake)
{
	if (!tbtDiag || !tcssXhci) return;
	xhciSetup();
	if (awake) xhciSnap(xhciAwake, sizeof(xhciAwake));
	char buf[1900];
	size_t n = 0;
	snAdd(n, sizeof(buf), snprintf(buf, sizeof(buf), "%02x:%02x.%x (%s): first check: %s", tcssXhci->getBusNumber(),
	      tcssXhci->getDeviceNumber(), tcssXhci->getFunctionNumber(), xhciDriver[0] ? xhciDriver : "no driver", xhciBoot));
	if (xhciSleep[0]) snAdd(n, sizeof(buf), snprintf(buf + n, sizeof(buf) - n, "; last sleep: %s", xhciSleep));
	if (xhciAwake[0]) snAdd(n, sizeof(buf), snprintf(buf + n, sizeof(buf) - n, "; awake after it: %s", xhciAwake));
	setProperty("TCSS xHCI", buf);
	if (awake) LOG("TCSS xHCI: %s", buf);
}

void S0ixStandby::releaseXhci()
{
	OSSafeReleaseNULL(xhciMap);
}
