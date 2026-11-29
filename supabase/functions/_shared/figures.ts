// The plant figures worked out from kWh (SOLAR-705 D3), one copy for the screens and the emails.
// Today's are the server's (plants.now_build, the same formula in SQL); a week, month or year
// tile and the report emails use these.

/** What the house used that the grid did not supply, at the import rate. No export income:
 *  no feed-in for us. */
export const saved = (home: number, imp: number, rate: number): number => Math.max(0, home - imp) * rate;

/** 1 - imported / home, as a % from 0 to 100; null until home is above 0. */
export const independence = (home: number, imp: number): number | null =>
  home > 0 ? Math.max(0, Math.min(100, (1 - imp / home) * 100)) : null;

/** D4: a previous period counts for a trend only with readings on 90% of it. */
export const enoughToCompare = (have: number, of: number): boolean => of > 0 && have >= 0.9 * of;
