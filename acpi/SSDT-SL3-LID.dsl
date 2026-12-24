/*
 * Intel ACPI Component Architecture
 * AML/ASL+ Disassembler version 20200925 (64-bit version)
 * Copyright (c) 2000 - 2020 Intel Corporation
 * 
 * Disassembling to symbolic ASL+ operators
 *
 * Disassembly of iASLQ3TvaH.aml, Fri Dec 25 01:31:47 2026
 *
 * Original Table Header:
 *     Signature        "SSDT"
 *     Length           0x0000006A (106)
 *     Revision         0x02
 *     Checksum         0xD4
 *     OEM ID           "PONXAL"
 *     OEM Table ID     "SL3-LID"
 *     OEM Revision     0x00000001 (1)
 *     Compiler ID      "INTL"
 *     Compiler Version 0x20200925 (538970405)
 */
DefinitionBlock ("", "SSDT", 2, "PONXAL", "SL3-LID", 0x00000001)
{
    External (_GPE._L4D, MethodObj)    // 0 Arguments
    External (_SB_.LID0, DeviceObj)

    Scope (\_SB.LID0)
    {
        Name (_PRW, Package (0x02)  // _PRW: Power Resources for Wake
        {
            0x4D, 
            0x03
        })
        Method (LPOL, 0, Serialized)
        {
            \_GPE._L4D ()
        }
    }
}

