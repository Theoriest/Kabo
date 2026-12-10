// Receipt rendering: snapshot + template config -> HTML or ESC/POS.
// Presentation only — the document data is receipts.snapshot, which is
// why reprints stay faithful after prices change.

export type TemplateConfig = {
  header?: {
    shop_name?: boolean;
    phone?: boolean;
    kra_pin?: boolean;
    logo_url?: string;
    extra_lines?: string[];
  };
  title?: string;
  footer_lines?: string[];
  show?: {
    cashier?: boolean;
    customer?: boolean;
    mpesa_reference?: boolean;
  };
  labels?: Record<string, string>;
};

export type ReceiptRow = {
  id: string;
  receipt_type: string;
  receipt_number: number;
  snapshot: Record<string, unknown>;
  template: {
    config: TemplateConfig | null;
    language: string | null;
    paper_width_mm: number | null;
    name?: string | null;
  } | null;
};

const LABELS: Record<string, Record<string, string>> = {
  en: {
    receipt: "RECEIPT",
    sale: "SALES RECEIPT",
    supply_invoice: "SUPPLY INVOICE",
    supply_grn: "GOODS RECEIVED NOTE",
    repayment: "REPAYMENT SLIP",
    item: "ITEM",
    qty: "QTY",
    price: "PRICE",
    total: "TOTAL",
    date: "DATE",
    cashier: "CASHIER",
    customer: "CUSTOMER",
    paid: "PAID",
    thank_you: "Thank you for your business",
  },
  sw: {
    receipt: "RISITI",
    sale: "RISITI YA MAUZO",
    supply_invoice: "ANKARA YA BIDHAA",
    supply_grn: "RISITI YA KUPokea BIDHAA",
    repayment: "RISITI YA MALIPO",
    item: "BIDHAA",
    qty: "IDADI",
    price: "BEI",
    total: "JUMLA",
    date: "TAREHE",
    cashier: "MUUZAJI",
    customer: "MTEJA",
    paid: "AMELIPA",
    thank_you: "Asante sana kwa biashara",
  },
};

function labels(row: ReceiptRow): Record<string, string> {
  const lang = row.template?.language === "sw" ? "sw" : "en";
  return { ...LABELS[lang], ...(row.template?.config?.labels ?? {}) };
}

function fmtMoney(n: unknown): string {
  const v = Number(n ?? 0);
  return v.toLocaleString("en-KE", {
    minimumFractionDigits: 2,
    maximumFractionDigits: 2,
  });
}

function fmtQty(n: unknown): string {
  return String(Number(n ?? 0));
}

type Snapshot = {
  receipt_type?: string;
  generated_at?: string;
  shop?: { name?: string; phone?: string; kra_pin?: string };
  sale?: { receipt_number?: number; sold_at?: string; mpesa_reference?: string };
  cashier?: { full_name?: string };
  customer?: { name?: string; phone?: string };
  items?: Array<{
    name?: string;
    quantity?: unknown;
    unit_price?: unknown;
    line_total?: unknown;
  }>;
  payments?: Array<{ method?: string; amount?: unknown; reference?: string }>;
  totals?: { total?: unknown };
};

// ----------------------------------------------------------------
// HTML (browser print / print-to-PDF)
// ----------------------------------------------------------------
export function renderHtml(row: ReceiptRow): string {
  const snap = row.snapshot as Snapshot;
  const cfg = row.template?.config ?? {};
  const L = labels(row);
  const width = row.template?.paper_width_mm ?? 80;
  const show = cfg.show ?? {};
  const header = cfg.header ?? {};

  const items = (snap.items ?? [])
    .map(
      (i) => `<tr>
        <td>${escapeHtml(i.name ?? "")}</td>
        <td class="r">${fmtQty(i.quantity)}</td>
        <td class="r">${fmtMoney(i.unit_price)}</td>
        <td class="r">${fmtMoney(i.line_total)}</td>
      </tr>`,
    )
    .join("\n");

  const payments = (snap.payments ?? [])
    .map(
      (p) => `<tr><td>${escapeHtml(String(p.method ?? ""))}</td>
        <td class="r">${fmtMoney(p.amount)}</td>
        <td>${escapeHtml(p.reference ?? "")}</td></tr>`,
    )
    .join("\n");

  return `<!doctype html>
<html>
<head>
<meta charset="utf-8">
<title>${escapeHtml(L.receipt)} #${row.receipt_number}</title>
<style>
  @page { size: ${width}mm auto; margin: 3mm; }
  body { width: ${width}mm; font-family: ui-monospace, "Courier New", monospace;
         font-size: 10px; margin: 0; }
  h1 { font-size: 13px; text-align: center; margin: 2px 0; }
  .center { text-align: center; }
  table { width: 100%; border-collapse: collapse; }
  td, th { padding: 1px 2px; vertical-align: top; }
  th { text-align: left; border-bottom: 1px dashed #000; }
  .r { text-align: right; }
  .rule { border-top: 1px dashed #000; margin: 3px 0; }
  .totals td { font-weight: bold; }
</style>
</head>
<body>
  ${header.logo_url ? `<div class="center"><img src="${escapeHtml(header.logo_url)}" alt="" style="max-width:40mm"></div>` : ""}
  ${header.shop_name === false ? "" : `<h1>${escapeHtml(snap.shop?.name ?? "")}</h1>`}
  <div class="center">
    ${header.phone === false ? "" : escapeHtml(snap.shop?.phone ?? "")}
    ${header.kra_pin === false ? "" : `<br>PIN: ${escapeHtml(snap.shop?.kra_pin ?? "")}`
  }</div>
  ${header.extra_lines?.map((l) => `<div class="center">${escapeHtml(l)}</div>`).join("") ?? ""}
  <div class="rule"></div>
  <div class="center">${escapeHtml(cfg.title ?? L[String(snap.receipt_type ?? "sale")] ?? L.receipt)}</div>
  <div>${L.date}: ${escapeHtml(String(snap.sale?.sold_at ?? snap.generated_at ?? "").slice(0, 16))}</div>
  <div>${L.receipt}: #${row.receipt_number}</div>
  ${show.cashier !== false && snap.cashier?.full_name ? `<div>${L.cashier}: ${escapeHtml(snap.cashier.full_name)}</div>` : ""}
  ${show.customer !== false && snap.customer?.name ? `<div>${L.customer}: ${escapeHtml(snap.customer.name)} ${escapeHtml(snap.customer.phone ?? "")}</div>` : ""}
  <div class="rule"></div>
  <table>
    <tr><th>${L.item}</th><th class="r">${L.qty}</th><th class="r">${L.price}</th><th class="r">${L.total}</th></tr>
    ${items}
  </table>
  <div class="rule"></div>
  <table class="totals">
    <tr><td>${L.total}</td><td class="r">${fmtMoney(snap.totals?.total)}</td></tr>
  </table>
  ${payments ? `<div class="rule"></div><table>${payments}</table>` : ""}
  ${show.mpesa_reference !== false && snap.sale?.mpesa_reference ? `<div>REF: ${escapeHtml(snap.sale.mpesa_reference)}</div>` : ""}
  <div class="rule"></div>
  <div class="center">${(cfg.footer_lines ?? [L.thank_you]).map((l) => escapeHtml(l)).join("<br>")}</div>
</body>
</html>`;
}

// ----------------------------------------------------------------
// ESC/POS (thermal receipt printers: 32 chars @58mm, 48 chars @80mm)
// ----------------------------------------------------------------
export function renderEscPos(row: ReceiptRow): Uint8Array {
  const snap = row.snapshot as Snapshot;
  const cfg = row.template?.config ?? {};
  const L = labels(row);
  const width = row.template?.paper_width_mm === 58 ? 32 : 48;
  const show = cfg.show ?? {};
  const lines: string[] = [];

  const center = (s: string) => s.padStart(Math.floor((width + s.length) / 2)).padEnd(width);
  const row2 = (l: string, r: string) =>
    (l.length + r.length >= width
      ? l.slice(0, width - r.length - 1) + " " + r
      : l.padEnd(width - r.length) + r);

  if (cfg.header?.shop_name !== false) lines.push(center(String(snap.shop?.name ?? "")));
  if (cfg.header?.phone !== false) lines.push(center(String(snap.shop?.phone ?? "")));
  if (cfg.header?.kra_pin !== false && snap.shop?.kra_pin) {
    lines.push(center("PIN: " + snap.shop.kra_pin));
  }
  for (const l of cfg.header?.extra_lines ?? []) lines.push(center(l));
  lines.push("-".repeat(width));
  lines.push(center(cfg.title ?? L[String(snap.receipt_type ?? "sale")] ?? L.receipt));
  lines.push(
    row2(L.date + ": " + String(snap.sale?.sold_at ?? snap.generated_at ?? "").slice(0, 16), ""),
  );
  lines.push(row2(L.receipt + ": #" + row.receipt_number, ""));
  if (show.cashier !== false && snap.cashier?.full_name) {
    lines.push(row2(L.cashier + ": " + snap.cashier.full_name, ""));
  }
  if (show.customer !== false && snap.customer?.name) {
    lines.push(row2(L.customer + ": " + snap.customer.name, String(snap.customer.phone ?? "")));
  }
  lines.push("-".repeat(width));
  lines.push(row2(L.item, L.qty + "  " + L.total));
  for (const i of snap.items ?? []) {
    lines.push(String(i.name ?? "").slice(0, width));
    lines.push(
      row2(
        "  " + fmtQty(i.quantity) + " x " + fmtMoney(i.unit_price),
        fmtMoney(i.line_total),
      ),
    );
  }
  lines.push("-".repeat(width));
  lines.push(row2(L.total, fmtMoney(snap.totals?.total)));
  for (const p of snap.payments ?? []) {
    lines.push(row2("  " + String(p.method ?? ""), fmtMoney(p.amount)));
  }
  if (show.mpesa_reference !== false && snap.sale?.mpesa_reference) {
    lines.push("REF: " + snap.sale.mpesa_reference);
  }
  lines.push("-".repeat(width));
  const footer = cfg.footer_lines?.length
    ? cfg.footer_lines
    : [L.thank_you];
  for (const f of footer) lines.push(center(f));
  lines.push("\n\n");

  // ESC @ (init), ESC a 1 (center not needed: text pre-aligned), GS V 1 (full cut)
  const body = lines.join("\r\n");
  const encoder = new TextEncoder();
  const text = encoder.encode(body);
  const init = new Uint8Array([0x1b, 0x40]);
  const cut = new Uint8Array([0x1d, 0x56, 0x01]);
  const out = new Uint8Array(init.length + text.length + cut.length);
  out.set(init, 0);
  out.set(text, init.length);
  out.set(cut, init.length + text.length);
  return out;
}

function escapeHtml(s: string): string {
  // Entity strings are built at runtime so this file stays plain text.
  const ent = (name: string) => "&" + name + ";";
  return s
    .replaceAll("&", ent("amp"))
    .replaceAll("<", ent("lt"))
    .replaceAll(">", ent("gt"))
    .replaceAll('"', ent("quot"));
}
