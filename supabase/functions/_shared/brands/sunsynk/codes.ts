// SunSynk inverter fault codes (SOLAR-863). Taken from SunSynk's own manuals only
// (sunsynk.org/api/manuals, fetched 2026-12-08); `says` and `check` are our own words.
// `check` is only what an owner can safely do: no setting changes, nothing opened.
// One list: the app, fault emails and help pages read it from here. Not read from the
// inverter yet; mapping SunSynk's fault words to these codes is SOLAR-192.
// Gap: three-phase manuals not read yet (sunsynk.org allows 10 downloads a day).

/** SunSynk's manuals, by index; `src` below points at [manual, pdf page]. */
export const SUNSYNK_MANUALS = [
  "https://www.sunsynk.org/uploads/public/manuals/SYNK-5K-SG04LP1-SM2_UserManual_v4_English.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/SYNK-8K-SG05LP1-SM2_UserManual_v6_English.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/Sunsynk_Ecco_7kW_SG05LP1_UserManual_v8_English.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/Sunsynk_Ecco_8kW_SG05LP1_UserManual_v20_English.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/Sunsynk_Ecco_SG04LP1_UserManual_v29_English.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/Sunsynk_Hybrid_Inverter_8kW_UserManual_v34_English.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/Sunsynk_Max_UserManual_v20_English.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/SUNSYNK-(3.6-5)K-SG03LP1_v44_-_en.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/Sunsynk_Hybrid_Inverter_10-12kW_UserManual_v8_English.pdf",
] as const;

export type InverterCode = {
  /** as the inverter shows it, e.g. "F56" */
  code: string;
  /** SunSynk's own name in the manual's code table */
  name: string;
  /** what it means, in plain words */
  says: string;
  /** what an owner can safely check; absent when there is nothing to do */
  check?: string;
  /** [index into SUNSYNK_MANUALS, pdf page] for every manual that lists it */
  src: ReadonlyArray<readonly [number, number]>;
};

export const SUNSYNK_CODES: readonly InverterCode[] = [
  { code: "F01", name: "DC_Inversed_Failure", says: "The panel or battery wiring is the wrong way round.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F02", name: "DC_Insulation_Failure", says: "Poor insulation on the panel wiring.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F03", name: "GFDI_Failure", says: "Current leaking to earth.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F04", name: "GFDI_Ground_Failure", says: "Current leaking to earth on the earth wire.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F05", name: "EEPROM_Read_Failure", says: "The inverter couldn't read its own memory.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F06", name: "EEPROM_Write_Failure", says: "The inverter couldn't save to its own memory.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F07", name: "GFDI_Fuse_Failure", says: "The earth fault fuse has blown.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F08", name: "GFDI_Relay_Failure", says: "The earth fault switch inside the inverter has a problem.", src: [[0, 78], [0, 80], [1, 70], [1, 72], [2, 69], [2, 72], [3, 79], [3, 81], [4, 79], [4, 81], [5, 71], [5, 73], [6, 85], [6, 87], [7, 83], [8, 83]] },
  { code: "F09", name: "IGBT_Failure", says: "A power part inside the inverter failed.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F10", name: "AuxPowerBoard_Failure", says: "The inverter's internal power board failed.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F11", name: "AC_MainContactor_Failure", says: "The main AC switch inside the inverter failed.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F12", name: "AC_SlaveContactor_Failure", says: "The second AC switch inside the inverter failed.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F13", name: "Working_Mode_change", says: "The inverter changed how it runs.", check: "It usually clears by itself.", src: [[0, 78], [0, 80], [1, 70], [1, 72], [2, 69], [2, 72], [3, 79], [3, 81], [4, 79], [4, 81], [5, 71], [5, 73], [6, 85], [6, 87], [7, 83], [8, 83]] },
  { code: "F14", name: "DC_OverCurr_Failure", says: "Too much current on the panel or battery side.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F15", name: "AC_OverCurr_Failure", says: "Too much AC current.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F16", name: "GFCI_Failure", says: "Current leaking to earth.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F17", name: "Tz_COM_OC_Fault", says: "Current too high inside the inverter.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F18", name: "Tz_Ac_OverCurr_Fault", says: "The house asked for more power than the inverter can give.", check: "Switch off big appliances and see if it clears.", src: [[0, 78], [0, 80], [1, 70], [1, 72], [2, 69], [2, 72], [3, 79], [3, 81], [4, 79], [4, 81], [5, 71], [5, 73], [6, 85], [6, 87], [7, 83], [8, 83]] },
  { code: "F19", name: "Tz_Integ_Fault", says: "A fault inside the inverter.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F20", name: "Tz_Dc_OverCurr_Fault", says: "Too much current on the panel or battery side.", check: "A big appliance starting during a power cut can cause it. Switch some off.", src: [[0, 78], [0, 80], [1, 70], [1, 72], [2, 70], [2, 72], [3, 79], [3, 81], [4, 79], [4, 81], [5, 71], [5, 73], [6, 85], [6, 87], [7, 83], [8, 83]] },
  { code: "F21", name: "Tz_GFDI_OC_Fault", says: "Current leaking to earth.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F22", name: "Tz_EmergStop_Fault", says: "The inverter's emergency stop was triggered.", src: [[0, 78], [0, 80], [1, 70], [1, 72], [2, 70], [2, 72], [3, 79], [3, 81], [4, 79], [4, 81], [5, 73], [6, 85], [6, 87], [7, 83], [8, 83]] },
  { code: "F23", name: "Tz_GFCI_OC_Fault", says: "Current leaking to earth, often from damp or damaged panel wiring.", check: "It often comes after rain. See if it clears once things dry.", src: [[0, 78], [0, 80], [1, 70], [1, 72], [2, 70], [2, 72], [3, 79], [3, 81], [4, 79], [4, 81], [5, 71], [5, 73], [6, 85], [6, 87], [7, 83], [8, 83]] },
  { code: "F24", name: "DC_Insulation_Fault", says: "Panel wiring insulation too low, often from damp.", check: "It often comes after rain. See if it clears once things dry.", src: [[0, 78], [0, 80], [1, 70], [1, 72], [2, 70], [2, 72], [3, 79], [3, 81], [4, 79], [4, 81], [5, 71], [5, 73], [6, 85], [6, 87], [7, 83], [8, 83]] },
  { code: "F25", name: "DC_Feedback_Fault", says: "A DC fault inside the inverter.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F26", name: "BusUnbalance_Fault", says: "The inverter's internal voltages are out of balance.", check: "Wait 5 minutes. It often clears by itself.", src: [[0, 78], [0, 80], [1, 70], [1, 72], [2, 70], [2, 72], [3, 79], [3, 81], [4, 79], [4, 81], [5, 71], [5, 73], [6, 85], [6, 87], [7, 83], [8, 83]] },
  { code: "F27", name: "DC_Insulation_ISO_Fault", says: "Panel wiring insulation fault.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F28", name: "DCIOver_M1_Fault", says: "Too much DC current on the AC side.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F29", name: "AC_AirSwitch_Fault", says: "Inverters working together lost contact with each other.", check: "Normal for a few minutes while a system of several inverters starts.", src: [[0, 78], [0, 80], [1, 70], [1, 72], [2, 70], [2, 72], [3, 79], [3, 81], [4, 79], [4, 81], [5, 71], [5, 73], [6, 85], [6, 87], [7, 83], [8, 83]] },
  { code: "F30", name: "AC_MainContactor_Fault", says: "The main AC switch inside the inverter has a fault.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F31", name: "AC_SlaveContactor_Fault", says: "The second AC switch inside the inverter has a fault.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F32", name: "DCIOver_M2_FaulT", says: "Too much DC current on the AC side.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F33", name: "AC_OverCurr_Fault", says: "Too much AC current.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F34", name: "AC_Overload_Fault", says: "The house is drawing more than the inverter can give.", check: "Switch off big appliances and see if it clears.", src: [[0, 79], [0, 80], [1, 70], [1, 72], [2, 70], [2, 72], [3, 79], [3, 81], [4, 79], [4, 81], [5, 71], [5, 73], [6, 85], [6, 87], [7, 83], [8, 83]] },
  { code: "F35", name: "AC_NoUtility_Fault", says: "No grid power.", check: "Check if there's a power cut in your area, and that the inverter's grid breaker is on.", src: [[0, 79], [0, 80], [1, 71], [1, 72], [2, 70], [2, 72], [3, 80], [3, 81], [4, 80], [4, 81], [5, 72], [5, 73], [6, 86], [6, 87], [7, 84], [8, 84]] },
  { code: "F36", name: "AC_GridPhaseSeque_Fault", says: "The grid's phases are in the wrong order.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F37", name: "AC_Volt_Unbalance_Fault", says: "Grid voltage is uneven between phases.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F38", name: "AC_Curr_Unbalance_Fault", says: "Grid current is uneven between phases.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F39", name: "INT_AC_OverCurr_Fault", says: "Too much AC current inside the inverter.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F40", name: "INT_DC_OverCurr_Fault", says: "Too much DC current inside the inverter.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F41", name: "AC_WU_OverVolt_Fault", says: "One inverter in a system of several is off, so the others stopped.", check: "On Equipment, see if one inverter shows no readings.", src: [[0, 79], [0, 80], [1, 71], [1, 72], [2, 70], [2, 72], [3, 80], [3, 81], [4, 80], [4, 81], [5, 72], [5, 73], [6, 86], [6, 87], [7, 84], [8, 84]] },
  { code: "F42", name: "AC_WU_UnderVolt_Fault", says: "Grid voltage too low.", check: "It clears when the grid recovers.", src: [[0, 79], [0, 80], [1, 71], [1, 72], [2, 71], [2, 72], [3, 80], [3, 81], [4, 80], [4, 81], [5, 72], [5, 73], [6, 86], [6, 87], [7, 84], [8, 84]] },
  { code: "F43", name: "AC_VW_OverVolt_Fault", says: "Grid voltage too high.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F44", name: "AC_VW_UnderVolt_Fault", says: "Grid voltage too low.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F45", name: "AC_UV_OverVolt_Fault", says: "Grid voltage too high.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F46", name: "AC_UV_UnderVolt_Fault", says: "Grid voltage too low.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F47", name: "AC_OverFreq_Fault", says: "Grid frequency too high.", check: "It clears when the grid settles.", src: [[0, 79], [0, 80], [1, 71], [1, 72], [2, 71], [2, 72], [3, 80], [3, 81], [4, 80], [4, 81], [5, 72], [5, 73], [6, 86], [6, 87], [7, 84], [8, 84]] },
  { code: "F48", name: "AC_UnderFreq_Fault", says: "Grid frequency too low.", check: "It clears when the grid settles.", src: [[0, 79], [0, 80], [1, 71], [1, 72], [2, 71], [2, 72], [3, 80], [3, 81], [4, 80], [4, 81], [5, 72], [5, 73], [6, 86], [6, 87], [7, 84], [8, 84]] },
  { code: "F49", name: "AC_U_GridCurr_DcHigh_Fault", says: "Too much DC in the grid current.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F50", name: "AC_V_GridCurr_DcHigh_Fault", says: "Too much DC in the grid current.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F51", name: "AC_W_GridCurr_DcHigh_Fault", says: "Too much DC in the grid current.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F52", name: "AC_A_InductCurr_DcHigh_Fault", says: "Too much DC in the inverter's internal current.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F53", name: "AC_B_InductCurr_DcHigh_Fault", says: "Too much DC in the inverter's internal current.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F54", name: "AC_C_InductCurr_DcHigh_Fault", says: "Too much DC in the inverter's internal current.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F55", name: "DC_VoltHigh_Fault", says: "Battery-side voltage too high.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F56", name: "DC_VoltLow_Fault", says: "Battery voltage too low.", check: "See the battery charge on Live. It clears once solar or the grid charges it.", src: [[0, 79], [0, 80], [1, 71], [1, 72], [2, 71], [2, 72], [3, 80], [3, 81], [4, 80], [4, 81], [5, 72], [5, 73], [6, 86], [6, 87], [7, 84], [8, 84]] },
  { code: "F57", name: "AC_BackFeed_Fault", says: "Power flowing back the wrong way.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F58", name: "AC_U_GridCurr_High_Fault", says: "The inverter lost contact with the battery.", check: "See if the battery's own lights or screen show a fault.", src: [[0, 79], [0, 80], [1, 71], [1, 72], [2, 71], [2, 72], [3, 80], [3, 81], [4, 80], [4, 81], [5, 72], [5, 73], [6, 86], [6, 87], [7, 84], [8, 84]] },
  { code: "F59", name: "AC_V_GridCurr_High_Fault", says: "Grid current too high.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F60", name: "AC_W_GridCurr_High_Fault", says: "Grid current too high.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F61", name: "AC_A_InductCurr_High_Fault", says: "Current too high inside the inverter.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F62", name: "AC_B_InductCurr_High_Fault", says: "Current too high inside the inverter.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87]] },
  { code: "F63", name: "ARC_Fault", says: "Arc fault on the panel wiring. Used on US models only.", src: [[0, 79], [0, 80], [1, 71], [1, 72], [2, 71], [2, 72], [3, 80], [3, 81], [4, 80], [4, 81], [5, 72], [5, 73], [6, 86], [6, 87], [7, 84], [8, 84]] },
  { code: "F64", name: "Heatsink_HighTemp_Fault", says: "The inverter is too hot.", check: "Make sure air can move around it and no sun shines on it.", src: [[0, 79], [0, 80], [1, 71], [1, 72], [2, 71], [2, 72], [3, 80], [3, 81], [4, 80], [4, 81], [5, 72], [5, 73], [6, 86], [6, 87], [7, 84], [8, 84]] },
];

const byCode = new Map(SUNSYNK_CODES.map((c) => [c.code, c]));
/** The entry for a code as the inverter shows it ("F56" or "f56"); undefined when unknown. */
export const sunsynkCode = (code: string) => byCode.get(code.trim().toUpperCase());
