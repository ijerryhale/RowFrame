import type { Dataset } from "../api/client";
import type { components } from "../api/v1.generated";

type Measure = Dataset["measures"][number];
type ResultMeasure = components["schemas"]["ResultMeasure"];

const prefixes = {
  sum: "Sum of",
  min: "Minimum of",
  max: "Maximum of",
  average: "Average of",
  distinctCount: "Distinct count of",
};

export function measureLabel(measure: Measure, curated = false): string {
  if (curated || measure.aggregation === "rowCount") return measure.label;
  const label = measure.suggested === undefined ? measure.label.toLowerCase() : measure.label;
  return `${prefixes[measure.aggregation]} ${label}`;
}

export function formatMeasureValue(exact: string, measure: ResultMeasure): string {
  if (!measure.format) return exact;
  const [whole, fraction = ""] = exact.split(".");
  const digits = fraction.padEnd(measure.decimalScale ?? fraction.length, "0");
  const grouped = whole.replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  const value = digits.length ? `${grouped}.${digits}` : grouped;
  return measure.format === "currency" && measure.currencyCode ? `${measure.currencyCode} ${value}` : value;
}
