/*
 * Example for s0ixlidpoll (#39), from pnxl's Surface Laptop 3 (Ice Lake).
 * Fits only that DSDT: its lid GPIO is GPE 0x4D, handled by _GPE._L4D,
 * which reads the lid pin, flips the pin polarity for the next change and
 * notifies LID0 only when the state changed, so it is safe to call
 * repeatedly. Check your own handler for that before polling it.
 *
 * Try s0ixhaltgpe=0x4d first (no SSDT, no polling): macOS keeps handling the
 * lid GPE while awake and the kext arms it for the Deep Idle halt.
 *
 * Boot-args with this SSDT: s0ixlidpoll=LPOL (s0ixlidpollms=1000 default).
 */
DefinitionBlock ("", "SSDT", 2, "S0IX", "LIDPOLL", 0x00000001)
{
    External (_GPE._L4D, MethodObj)    // 0 Arguments
    External (_SB_.LID0, DeviceObj)

    If (_OSI ("Darwin"))
    {
        Scope (\_SB.LID0)
        {
            Name (_PRW, Package (0x02)  // _PRW: wake from Deep Idle on GPE 0x4D
            {
                0x4D,
                0x03
            })
            Method (LPOL, 0, Serialized)   // run the lid GPE handler (s0ixlidpoll=LPOL)
            {
                \_GPE._L4D ()
            }
        }
    }
}
