export const defaultReportLayout = {
  levels: [], showRowTotals: true, showColumnTotals: true, showGrandTotal: true,
};

export function savedDefinition(pivot, display = {}) {
  return {
    formatVersion: 2,
    pivot,
    display: { memberLabels: "both", measureAxis: "columns", excludeZeros: false, ...display },
    layout: defaultReportLayout,
  };
}
