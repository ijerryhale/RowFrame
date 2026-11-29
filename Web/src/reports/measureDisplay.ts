import type { Dataset } from "../api/client";
import type { components } from "../api/v1.generated";

type Measure = Dataset["measures"][number];
type ResultMeasure = components["schemas"]["ResultMeasure"];

export const measurePrefixes = {
  sum: "Sum of",
  min: "Minimum of",
  max: "Maximum of",
  average: "Average of",
  distinctCount: "Distinct count of",
};

export function measureLabel(measure: Measure, curated = false): string {
  if (curated || measure.aggregation === "rowCount" || measure.aggregation === "weightedRatio" || measure.aggregation === "percentOfTotal") return measure.label;
  const label = measure.suggested === undefined ? measure.label.toLowerCase() : measure.label;
  return `${measurePrefixes[measure.aggregation]} ${label}`;
}

export function formatMeasureValue(exact: string, measure: ResultMeasure): string {
  if (!measure.format) return exact;
  const sign = exact.startsWith("-") ? "-" : "";
  const [whole, fraction = ""] = exact.slice(sign.length).split(".");
  const percentage = measure.format === "percentage";
  const displayWhole = percentage ? (whole + fraction.padEnd(2, "0").slice(0, 2)).replace(/^0+(?=\d)/, "") : whole;
  const scale = measure.decimalScale ?? fraction.length;
  const digits = percentage ? fraction.slice(2).padEnd(Math.max(0, scale - 2), "0") : fraction.padEnd(scale, "0");
  const grouped = sign + displayWhole.replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  const value = digits.length ? `${grouped}.${digits}` : grouped;
  if (percentage) return `${value}%`;
  if (measure.format === "rate" && measure.unit) return `${value} ${measure.unit}`;
  if (measure.format === "currency" && measure.currencyCode) return `${measure.currencyCode} ${value}`;
  return value;
}
