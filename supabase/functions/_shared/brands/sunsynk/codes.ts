// SunSynk inverter fault (F) and warning (W) codes (SOLAR-863). Taken from SunSynk's own
// manuals only (sunsynk.org/api/manuals, fetched 2026-12-08 and 09); `says` and `check` are our
// own words. `check` is only what an owner can safely do: no setting changes, nothing opened.
// One list: the app, fault emails and help pages read it from here. Not read from the
// inverter yet; mapping SunSynk's fault words to these codes, and knowing a plant's model
// group, is SOLAR-192. Not read yet: 80K, High Voltage Series, Acure, Maximus (image-only).

/** SunSynk's manuals, by index; `src` below points at [manual, pdf page]. */
export const SUNSYNK_MANUALS = [
  "https://www.sunsynk.org/uploads/public/manuals/SYNK-5K-SG04LP1-SM2_UserManual_v4_English.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/SYNK-8K-SG05LP1-SM2_UserManual_v6_English.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/Sunsynk_Ecco_7kW_SG05LP1_UserManual_v8_English.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/Sunsynk_Ecco_8kW_SG05LP1_UserManual_v20_English.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/Sunsynk_Ecco_SG04LP1_UserManual_v29_English.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/Sunsynk_Hybrid_Inverter_8kW_UserManual_v34_English.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/Sunsynk_Max_UserManual_v20_English.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/SS_3.6_5_7kW_ELITE_HYB_1P_IP65_00_UserManual_v13_English.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/SUNSYNK-20K-SG05LP3-EU-SM2_UserManual_v6_English.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/Sunsynk_ThreePhaseHI_5_25K_UserManual_v10_English.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/Sunsynk_ThreePhaseHI_29.9-50K_UserManual_v34_English.pdf",
  "https://www.sunsynk.org/uploads/1787745405939-SUNSYNK-30K-SG02HP3-EU-AM3_User-Manual_v2_English.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/Sunsynk_ThreePhaseHI_8_12K_UserManual_v41_English.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/Sunsynk_LP_Range_UserManual_v8.pdf",
  "https://www.sunsynk.org/uploads/1789718742913-Sunsynk_LP-3P-IP65_UserManual_v7.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/Sunsynk_Lynks_Range_UserManual_v4.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/SUNSYNK-(3.6-5)K-SG03LP1_v44_-_en.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/Sunsynk_Hybrid_Inverter_10-12kW_UserManual_v8_English.pdf",
  "https://www.sunsynk.org/uploads/public/manuals/SYNK-16K-SG01LP1PLUS_UserManual_v1_English.pdf",
] as const;

/** Models whose manuals give some codes another meaning. hv: three-phase 20K SG05LP3, 5-25K,
 * 29.9-50K and 30K SG02HP3 (the only ones with W codes). lp: LP range, Lynks, LP-3P. */
export type ModelGroup = "hv" | "lp";

type Meaning = {
  /** SunSynk's own name in the manual's code table */
  name: string;
  /** what it means, in plain words */
  says: string;
  /** what an owner can safely check; absent when there is nothing to do */
  check?: string;
  /** [index into SUNSYNK_MANUALS, pdf page] for every manual that gives this meaning */
  src: ReadonlyArray<readonly [number, number]>;
};

export type InverterCode = Meaning & {
  /** as the inverter shows it, e.g. "F56" */
  code: string;
  /** the meaning on a model group whose manuals say something else */
  other?: ReadonlyArray<Meaning & { group: ModelGroup }>;
};

export const SUNSYNK_CODES: readonly InverterCode[] = [
  { code: "F01", name: "DC_Inversed_Failure", says: "The panel or battery wiring is the wrong way round.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 82], [9, 68], [10, 79], [11, 83], [12, 79], [12, 81]] },
  { code: "F02", name: "DC_Insulation_Failure", says: "Poor insulation on the panel wiring.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 82], [9, 68], [10, 79], [11, 83], [12, 81]] },
  { code: "F03", name: "GFDI_Failure", says: "Current leaking to earth.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 82], [9, 68], [10, 79], [11, 83], [12, 81]] },
  { code: "F04", name: "GFDI_Ground_Failure", says: "Current leaking to earth on the earth wire.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 82], [9, 68], [10, 79], [11, 83], [12, 81]] },
  { code: "F05", name: "EEPROM_Read_Failure", says: "The inverter couldn't read its own memory.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 82], [9, 68], [10, 79], [11, 83], [12, 81]] },
  { code: "F06", name: "EEPROM_Write_Failure", says: "The inverter couldn't save to its own memory.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 82], [9, 68], [10, 79], [11, 83], [12, 81]] },
  { code: "F07", name: "GFDI_Fuse_Failure", says: "The earth fault fuse has blown.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [12, 79], [12, 81]], other: [{ group: "hv", name: "DCDC1_START_Failure", says: "A part on the battery side failed to start.", src: [[8, 82], [9, 68], [10, 79], [11, 83]] }, { group: "lp", name: "DC/DC_Softstart_Fault", says: "A part on the battery side failed to start.", src: [[13, 55], [14, 47], [15, 49]] }] },
  { code: "F08", name: "GFDI_Relay_Failure", says: "The earth fault switch inside the inverter has a problem.", src: [[0, 78], [0, 80], [1, 70], [1, 72], [2, 69], [2, 72], [3, 79], [3, 81], [4, 79], [4, 81], [5, 71], [5, 73], [6, 85], [6, 87], [7, 79], [7, 82], [12, 81], [16, 83], [17, 83], [18, 83]], other: [{ group: "hv", name: "DCDC2_START_Failure", says: "A second part on the battery side failed to start.", src: [[8, 82], [9, 68], [10, 79], [11, 83]] }] },
  { code: "F09", name: "IGBT_Failure", says: "A power part inside the inverter failed.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 82], [9, 68], [10, 79], [11, 83], [12, 81]] },
  { code: "F10", name: "AuxPowerBoard_Failure", says: "The inverter's internal power board failed.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 82], [9, 68], [10, 79], [11, 83], [12, 81], [13, 55], [14, 47], [15, 49]] },
  { code: "F11", name: "AC_MainContactor_Failure", says: "The main AC switch inside the inverter failed.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 82], [9, 68], [10, 80], [11, 83], [12, 81]] },
  { code: "F12", name: "AC_SlaveContactor_Failure", says: "The second AC switch inside the inverter failed.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 82], [9, 68], [10, 80], [11, 83], [12, 81]] },
  { code: "F13", name: "Working_Mode_change", says: "The inverter changed how it runs.", check: "It usually clears by itself.", src: [[0, 78], [0, 80], [1, 70], [1, 72], [2, 69], [2, 72], [3, 79], [3, 81], [4, 79], [4, 81], [5, 71], [5, 73], [6, 85], [6, 87], [7, 79], [7, 82], [8, 82], [9, 68], [10, 80], [11, 83], [12, 79], [12, 81], [13, 55], [14, 47], [15, 49], [16, 83], [17, 83], [18, 83]] },
  { code: "F14", name: "DC_OverCurr_Failure", says: "Too much current on the panel or battery side.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 82], [9, 68], [10, 80], [11, 83], [12, 81]] },
  { code: "F15", name: "AC_OverCurr_Failure", says: "Too much AC current.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 82], [9, 69], [10, 80], [11, 83], [12, 79], [12, 81], [13, 55], [14, 47], [15, 49]] },
  { code: "F16", name: "GFCI_Failure", says: "Current leaking to earth.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 82], [9, 69], [10, 80], [11, 83], [12, 79], [12, 82]] },
  { code: "F17", name: "Tz_COM_OC_Fault", says: "Current too high inside the inverter.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [12, 82]], other: [{ group: "hv", name: "Tz_PV_OverCurr_Fault", says: "Too much current from the panels.", src: [[8, 82], [9, 69], [10, 80], [11, 84]] }] },
  { code: "F18", name: "Tz_Ac_OverCurr_Fault", says: "The house asked for more power than the inverter can give.", check: "Switch off big appliances and see if it clears.", src: [[0, 78], [0, 80], [1, 70], [1, 72], [2, 69], [2, 72], [3, 79], [3, 81], [4, 79], [4, 81], [5, 71], [5, 73], [6, 85], [6, 87], [7, 79], [7, 82], [8, 82], [9, 69], [10, 80], [11, 84], [12, 79], [12, 82], [13, 55], [14, 47], [15, 49], [16, 83], [17, 83], [18, 83]] },
  { code: "F19", name: "Tz_Integ_Fault", says: "A fault inside the inverter.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 82], [9, 69], [10, 80], [11, 84], [12, 82]] },
  { code: "F20", name: "Tz_Dc_OverCurr_Fault", says: "Too much current on the panel or battery side.", check: "A big appliance starting during a power cut can cause it. Switch some off.", src: [[0, 78], [0, 80], [1, 70], [1, 72], [2, 70], [2, 72], [3, 79], [3, 81], [4, 79], [4, 81], [5, 71], [5, 73], [6, 85], [6, 87], [7, 79], [7, 82], [8, 83], [9, 69], [10, 80], [11, 84], [12, 79], [12, 82], [13, 56], [14, 48], [15, 50], [16, 83], [17, 83], [18, 83]] },
  { code: "F21", name: "Tz_GFDI_OC_Fault", says: "Current leaking to earth.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [12, 79], [12, 82]], other: [{ group: "hv", name: "Tz_HV_Overcurr_fault", says: "Too much current inside the inverter.", src: [[8, 83], [9, 69], [10, 80], [11, 84]] }] },
  { code: "F22", name: "Tz_EmergStop_Fault", says: "The inverter's emergency stop was triggered.", src: [[0, 78], [0, 80], [1, 70], [1, 72], [2, 70], [2, 72], [3, 79], [3, 81], [4, 79], [4, 81], [5, 73], [6, 85], [6, 87], [7, 80], [7, 82], [8, 83], [9, 69], [10, 80], [11, 84], [12, 79], [12, 82], [16, 83], [17, 83], [18, 83]] },
  { code: "F23", name: "Tz_GFCI_OC_Fault", says: "Current leaking to earth, often from damp or damaged panel wiring.", check: "It often comes after rain. See if it clears once things dry.", src: [[0, 78], [0, 80], [1, 70], [1, 72], [2, 70], [2, 72], [3, 79], [3, 81], [4, 79], [4, 81], [5, 71], [5, 73], [6, 85], [6, 87], [7, 80], [7, 82], [8, 83], [9, 69], [10, 80], [11, 84], [12, 80], [12, 82], [13, 56], [14, 48], [15, 50], [16, 83], [17, 83], [18, 83]] },
  { code: "F24", name: "DC_Insulation_Fault", says: "Panel wiring insulation too low, often from damp.", check: "It often comes after rain. See if it clears once things dry.", src: [[0, 78], [0, 80], [1, 70], [1, 72], [2, 70], [2, 72], [3, 79], [3, 81], [4, 79], [4, 81], [5, 71], [5, 73], [6, 85], [6, 87], [7, 80], [7, 82], [8, 83], [9, 69], [10, 81], [11, 84], [12, 80], [12, 82], [13, 56], [14, 48], [15, 50], [16, 83], [17, 83], [18, 83]] },
  { code: "F25", name: "DC_Feedback_Fault", says: "A DC fault inside the inverter.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 83], [9, 69], [10, 81], [11, 84], [12, 82]] },
  { code: "F26", name: "BusUnbalance_Fault", says: "The inverter's internal voltages are out of balance.", check: "Wait 5 minutes. It often clears by itself.", src: [[0, 78], [0, 80], [1, 70], [1, 72], [2, 70], [2, 72], [3, 79], [3, 81], [4, 79], [4, 81], [5, 71], [5, 73], [6, 85], [6, 87], [7, 80], [7, 82], [8, 83], [9, 69], [10, 81], [11, 84], [12, 80], [12, 82], [13, 56], [14, 48], [15, 50], [16, 83], [17, 83], [18, 83]] },
  { code: "F27", name: "DC_Insulation_ISO_Fault", says: "Panel wiring insulation fault.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 83], [9, 69], [10, 81], [11, 84], [12, 82]] },
  { code: "F28", name: "DCIOver_M1_Fault", says: "Too much DC current on the AC side.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 83], [9, 69], [10, 81], [11, 84], [12, 82]] },
  { code: "F29", name: "AC_AirSwitch_Fault", says: "Inverters working together lost contact with each other.", check: "Normal for a few minutes while a system of several inverters starts.", src: [[0, 78], [0, 80], [1, 70], [1, 72], [2, 70], [2, 72], [3, 79], [3, 81], [4, 79], [4, 81], [5, 71], [5, 73], [6, 85], [6, 87], [7, 80], [7, 82], [8, 83], [9, 70], [10, 81], [11, 84], [12, 80], [12, 82], [13, 56], [14, 48], [15, 50], [16, 83], [17, 83], [18, 83]] },
  { code: "F30", name: "AC_MainContactor_Fault", says: "The main AC switch inside the inverter has a fault.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 83], [9, 70], [10, 81], [11, 84], [12, 82]], other: [{ group: "lp", name: "Load current exceeding", says: "The house is drawing more than the inverter can give.", check: "Switch off big appliances and see if it clears.", src: [[13, 56], [14, 48], [15, 50]] }] },
  { code: "F31", name: "AC_SlaveContactor_Fault", says: "The second AC switch inside the inverter has a fault.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 83], [9, 70], [10, 81], [11, 84], [12, 82]] },
  { code: "F32", name: "DCIOver_M2_FaulT", says: "Too much DC current on the AC side.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 83], [9, 70], [10, 81], [11, 84], [12, 82]] },
  { code: "F33", name: "AC_OverCurr_Fault", says: "Too much AC current.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 83], [9, 70], [10, 81], [11, 85], [12, 81]] },
  { code: "F34", name: "AC_Overload_Fault", says: "The house is drawing more than the inverter can give.", check: "Switch off big appliances and see if it clears.", src: [[0, 79], [0, 80], [1, 70], [1, 72], [2, 70], [2, 72], [3, 79], [3, 81], [4, 79], [4, 81], [5, 71], [5, 73], [6, 85], [6, 87], [7, 80], [7, 82], [8, 83], [9, 70], [10, 81], [11, 85], [12, 80], [12, 81], [13, 56], [14, 48], [15, 50], [16, 83], [17, 83], [18, 83]] },
  { code: "F35", name: "AC_NoUtility_Fault", says: "No grid power.", check: "Check if there's a power cut in your area, and that the inverter's grid breaker is on.", src: [[0, 79], [0, 80], [1, 71], [1, 72], [2, 70], [2, 72], [3, 80], [3, 81], [4, 80], [4, 81], [5, 72], [5, 73], [6, 86], [6, 87], [7, 80], [7, 82], [8, 83], [9, 70], [10, 81], [11, 85], [12, 81], [13, 56], [14, 48], [15, 50], [16, 84], [17, 84], [18, 84]] },
  { code: "F36", name: "AC_GridPhaseSeque_Fault", says: "The grid's phases are in the wrong order.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [12, 81]], other: [{ group: "hv", name: "Reserved", says: "Not used on these models.", src: [[8, 83], [9, 70], [10, 81], [11, 85]] }] },
  { code: "F37", name: "AC_Volt_Unbalance_Fault", says: "Grid voltage is uneven between phases.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [12, 81]], other: [{ group: "hv", name: "Reserved", says: "Not used on these models.", src: [[8, 84], [9, 70], [10, 81], [11, 85]] }, { group: "lp", name: "Battery activation overcurrent", says: "Too much current while waking the battery.", src: [[13, 56], [14, 48], [15, 50]] }] },
  { code: "F38", name: "AC_Curr_Unbalance_Fault", says: "Grid current is uneven between phases.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [12, 81]], other: [{ group: "hv", name: "Reserved", says: "Not used on these models.", src: [[8, 84], [9, 70], [10, 81], [11, 85]] }] },
  { code: "F39", name: "INT_AC_OverCurr_Fault", says: "Too much AC current inside the inverter.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 84], [9, 70], [10, 81], [11, 85], [12, 81]], other: [{ group: "lp", name: "DC-DC over current", says: "Too much current on the battery side.", src: [[13, 56], [14, 48], [15, 50]] }] },
  { code: "F40", name: "INT_DC_OverCurr_Fault", says: "Too much DC current inside the inverter.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 84], [9, 70], [10, 81], [11, 85], [12, 81], [13, 56], [14, 48], [15, 50]] },
  { code: "F41", name: "AC_WU_OverVolt_Fault", says: "One inverter in a system of several is off, so the others stopped.", check: "On Equipment, see if one inverter shows no readings.", src: [[0, 79], [0, 80], [1, 71], [1, 72], [2, 70], [2, 72], [3, 80], [3, 81], [4, 80], [4, 81], [5, 72], [5, 73], [6, 86], [6, 87], [7, 80], [7, 82], [8, 84], [9, 70], [10, 81], [11, 85], [12, 80], [12, 81], [13, 56], [14, 48], [15, 50], [16, 84], [17, 84], [18, 84]] },
  { code: "F42", name: "AC_WU_UnderVolt_Fault", says: "Grid voltage too low.", check: "It clears when the grid recovers.", src: [[0, 79], [0, 80], [1, 71], [1, 72], [2, 71], [2, 72], [3, 80], [3, 81], [4, 80], [4, 81], [5, 72], [5, 73], [6, 86], [6, 87], [7, 80], [7, 82], [12, 80], [12, 81], [13, 56], [14, 48], [15, 50], [16, 84], [17, 84], [18, 84]], other: [{ group: "hv", name: "Parallel_Version_Fault", says: "Inverters working together run different software versions.", src: [[8, 84], [9, 70], [10, 81], [11, 85]] }] },
  { code: "F43", name: "AC_VW_OverVolt_Fault", says: "Grid voltage too high.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [12, 81]], other: [{ group: "hv", name: "Reserved", says: "Not used on these models.", src: [[8, 84], [9, 70], [10, 81], [11, 85]] }] },
  { code: "F44", name: "AC_VW_UnderVolt_Fault", says: "Grid voltage too low.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [12, 81]], other: [{ group: "hv", name: "Reserved", says: "Not used on these models.", src: [[8, 84], [9, 70], [10, 81], [11, 85]] }] },
  { code: "F45", name: "AC_UV_OverVolt_Fault", says: "Grid voltage too high.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 84], [9, 70], [10, 81], [11, 85], [12, 81], [13, 56], [14, 48], [15, 50]] },
  { code: "F46", name: "AC_UV_UnderVolt_Fault", says: "Grid voltage too low.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 84], [9, 70], [10, 82], [11, 85], [12, 80], [12, 81]] },
  { code: "F47", name: "AC_OverFreq_Fault", says: "Grid frequency too high.", check: "It clears when the grid settles.", src: [[0, 79], [0, 80], [1, 71], [1, 72], [2, 71], [2, 72], [3, 80], [3, 81], [4, 80], [4, 81], [5, 72], [5, 73], [6, 86], [6, 87], [7, 80], [7, 82], [8, 84], [9, 70], [10, 82], [11, 85], [12, 80], [12, 81], [13, 57], [14, 49], [15, 51], [16, 84], [17, 84], [18, 84]] },
  { code: "F48", name: "AC_UnderFreq_Fault", says: "Grid frequency too low.", check: "It clears when the grid settles.", src: [[0, 79], [0, 80], [1, 71], [1, 72], [2, 71], [2, 72], [3, 80], [3, 81], [4, 80], [4, 81], [5, 72], [5, 73], [6, 86], [6, 87], [7, 80], [7, 82], [8, 84], [9, 71], [10, 82], [11, 85], [12, 80], [12, 82], [13, 57], [14, 49], [15, 51], [16, 84], [17, 84], [18, 84]] },
  { code: "F49", name: "AC_U_GridCurr_DcHigh_Fault", says: "Too much DC in the grid current.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 84], [9, 71], [10, 82], [11, 85], [12, 82]] },
  { code: "F50", name: "AC_V_GridCurr_DcHigh_Fault", says: "Too much DC in the grid current.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [8, 84], [9, 71], [10, 82], [11, 85], [12, 82]] },
  { code: "F51", name: "AC_W_GridCurr_DcHigh_Fault", says: "Too much DC in the grid current.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [12, 82]], other: [{ group: "hv", name: "Battery_Temp_High_Fault", says: "The battery is too hot.", check: "Make sure air can move around the battery.", src: [[8, 84], [9, 71], [10, 82], [11, 85]] }] },
  { code: "F52", name: "AC_A_InductCurr_DcHigh_Fault", says: "Too much DC in the inverter's internal current.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [12, 82]], other: [{ group: "hv", name: "DC_VoltHigh_Fault", says: "Battery-side voltage too high.", src: [[8, 84], [9, 71], [10, 82], [11, 85]] }] },
  { code: "F53", name: "AC_B_InductCurr_DcHigh_Fault", says: "Too much DC in the inverter's internal current.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [12, 82]], other: [{ group: "hv", name: "DC_VoltLow_Fault", says: "Battery-side voltage too low.", src: [[8, 84], [9, 71], [10, 82], [11, 85]] }] },
  { code: "F54", name: "AC_C_InductCurr_DcHigh_Fault", says: "Too much DC in the inverter's internal current.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [12, 82]], other: [{ group: "hv", name: "BAT2_VoltHigh_Fault", says: "Battery 2 voltage too high.", src: [[8, 84], [9, 71], [10, 82], [11, 85]] }] },
  { code: "F55", name: "DC_VoltHigh_Fault", says: "Battery-side voltage too high.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [12, 81], [12, 82], [13, 57], [14, 49], [15, 51]], other: [{ group: "hv", name: "BAT1_VoltHigh_Fault", says: "Battery 1 voltage too high.", src: [[8, 84], [9, 71], [10, 82], [11, 85]] }] },
  { code: "F56", name: "DC_VoltLow_Fault", says: "Battery voltage too low.", check: "See the battery charge on Live. It clears once solar or the grid charges it.", src: [[0, 79], [0, 80], [1, 71], [1, 72], [2, 71], [2, 72], [3, 80], [3, 81], [4, 80], [4, 81], [5, 72], [5, 73], [6, 86], [6, 87], [7, 81], [7, 82], [12, 81], [12, 82], [13, 57], [14, 49], [15, 51], [16, 84], [17, 84], [18, 84]], other: [{ group: "hv", name: "BAT1_VoltLow_Fault", says: "Battery 1 voltage too low.", check: "See the battery charge on Live. It clears once solar or the grid charges it.", src: [[8, 84], [9, 71], [10, 82], [11, 86]] }] },
  { code: "F57", name: "AC_BackFeed_Fault", says: "Power flowing back the wrong way.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [12, 82]], other: [{ group: "hv", name: "BAT2_VoltLow_Fault", says: "Battery 2 voltage too low.", check: "See the battery charge on Live. It clears once solar or the grid charges it.", src: [[8, 84], [9, 71], [10, 82], [11, 86]] }] },
  { code: "F58", name: "AC_U_GridCurr_High_Fault", says: "The inverter lost contact with the battery.", check: "See if the battery's own lights or screen show a fault.", src: [[0, 79], [0, 80], [1, 71], [1, 72], [2, 71], [2, 72], [3, 80], [3, 81], [4, 80], [4, 81], [5, 72], [5, 73], [6, 86], [6, 87], [7, 81], [7, 82], [8, 85], [9, 71], [10, 82], [11, 86], [12, 81], [12, 82], [16, 84], [17, 84], [18, 84]] },
  { code: "F59", name: "AC_V_GridCurr_High_Fault", says: "Grid current too high.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [12, 82]], other: [{ group: "hv", name: "Reserved", says: "Not used on these models.", src: [[8, 85], [9, 71], [10, 82], [11, 86]] }] },
  { code: "F60", name: "AC_W_GridCurr_High_Fault", says: "Grid current too high.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [12, 82]], other: [{ group: "hv", name: "GEN_FAULT", says: "The generator's voltage or frequency is out of range.", check: "If you run a generator, see that it's running and has fuel.", src: [[8, 85], [9, 71], [10, 82], [11, 86]] }, { group: "lp", name: "Smoke alarm", says: "The inverter's smoke sensor went off.", check: "Look for smoke or a burning smell from a safe distance, and keep clear if there is any.", src: [[13, 57], [14, 49], [15, 51]] }] },
  { code: "F61", name: "AC_A_InductCurr_High_Fault", says: "Current too high inside the inverter.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [12, 82]], other: [{ group: "hv", name: "INVERTER_Manual_OFF", says: "The inverter was switched off by hand.", src: [[8, 85], [9, 71], [10, 82], [11, 86]] }, { group: "lp", name: "Bus one shutdown", says: "A power part inside the inverter shut down.", src: [[13, 57], [14, 49], [15, 51]] }] },
  { code: "F62", name: "AC_B_InductCurr_High_Fault", says: "Current too high inside the inverter.", src: [[0, 80], [1, 72], [2, 72], [3, 81], [4, 81], [5, 73], [6, 87], [7, 82], [12, 81], [12, 82]], other: [{ group: "hv", name: "DRMs0_stop", says: "An outside control signal told the inverter to stop.", src: [[8, 85], [9, 71], [10, 82], [11, 86]] }, { group: "lp", name: "DRMs0 stop", says: "An outside control signal told the inverter to stop.", src: [[13, 57], [14, 49], [15, 51]] }] },
  { code: "F63", name: "ARC_Fault", says: "Arc fault on the panel wiring. Used on US models only.", src: [[0, 79], [0, 80], [1, 71], [1, 72], [2, 71], [2, 72], [3, 80], [3, 81], [4, 80], [4, 81], [5, 72], [5, 73], [6, 86], [6, 87], [7, 81], [7, 82], [8, 85], [9, 71], [10, 82], [11, 86], [12, 81], [12, 82], [16, 84], [17, 84], [18, 84]], other: [{ group: "lp", name: "FAN Error", says: "A fan inside the inverter has a fault.", check: "Make sure nothing blocks the inverter's air vents.", src: [[13, 57], [14, 49], [15, 51]] }] },
  { code: "F64", name: "Heatsink_HighTemp_Fault", says: "The inverter is too hot.", check: "Make sure air can move around it and no sun shines on it.", src: [[0, 79], [0, 80], [1, 71], [1, 72], [2, 71], [2, 72], [3, 80], [3, 81], [4, 80], [4, 81], [5, 72], [5, 73], [6, 86], [6, 87], [7, 81], [7, 82], [8, 85], [9, 71], [10, 82], [11, 86], [12, 81], [12, 82], [13, 57], [14, 49], [15, 51], [16, 84], [17, 84], [18, 84]] },
  { code: "W01", name: "Reserved", says: "Not used.", src: [[9, 67], [10, 79], [11, 82]] },
  { code: "W02", name: "FAN_IN_Warn", says: "The fan that cools the inside of the inverter isn't running right.", check: "Make sure nothing blocks the inverter's air vents.", src: [[9, 67], [10, 79], [11, 82]] },
  { code: "W03", name: "Grid_phase_warn", says: "The grid's phases are in the wrong order.", src: [[9, 67], [10, 79], [11, 82]] },
  { code: "W04", name: "Meter_offline_warn", says: "The inverter lost touch with its power meter.", src: [[9, 67], [10, 79], [11, 82]] },
  { code: "W05", name: "CT_WRONG_direction_warn", says: "The grid current sensor reads the wrong way round.", src: [[9, 67], [10, 79], [11, 82]] },
  { code: "W06", name: "CT_Notconnect_warn", says: "The grid current sensor isn't connected.", src: [[9, 67], [10, 79], [11, 82]] },
  { code: "W07", name: "FAN_OUT1_Warn", says: "Outside fan 1 isn't running right.", check: "Make sure nothing blocks the inverter's air vents.", src: [[9, 67], [10, 79], [11, 82]] },
  { code: "W08", name: "FAN_OUT2_Warn", says: "Outside fan 2 isn't running right.", check: "Make sure nothing blocks the inverter's air vents.", src: [[9, 68], [10, 79], [11, 82]] },
  { code: "W09", name: "FAN_OUT3_Warn", says: "Outside fan 3 isn't running right.", check: "Make sure nothing blocks the inverter's air vents.", src: [[9, 68], [10, 79], [11, 82]] },
  { code: "W10", name: "VW_activate", says: "Grid voltage is high, so the inverter is cutting back what it sends.", check: "It clears when the grid settles.", src: [[9, 68], [10, 79], [11, 83]] },
  { code: "W31", name: "Battery_comm_warn", says: "Trouble talking to the battery.", check: "See if the battery's own lights or screen show a fault.", src: [[9, 68], [10, 79], [11, 83]] },
  { code: "W32", name: "Parallel_comm_warn", says: "Inverters working together are having trouble talking to each other.", src: [[9, 68], [10, 79], [11, 83]] },
];

const byCode = new Map(SUNSYNK_CODES.map((c) => [c.code, c]));
/** The meaning of a code as the inverter shows it ("F56", "f56"; "F5" is not F05), for the
 * plant's model group when known. Without a group: the meaning most models use. */
export const sunsynkCode = (code: string, group?: ModelGroup): (Meaning & { code: string }) | undefined => {
  const c = byCode.get(code.trim().toUpperCase());
  if (!c) return undefined;
  const o = group && c.other?.find((m) => m.group === group);
  return o ? { code: c.code, name: o.name, says: o.says, check: o.check, src: o.src } : c;
};
