// SMS message composition for the sms-send and daily-summary functions.
import { serviceClient } from "./supabase.ts";

export type Composed = { to: string; body: string; purpose: string };

// Estimated cost per SMS (KES) for the budget log.
export const SMS_COST_ESTIMATE = 1.0;

export async function composeLowStock(shopId: string): Promise<Composed[]> {
  const admin = serviceClient();
  const { data: products } = await admin
    .from("product_stock")
    .select("name, on_hand, reorder_level")
    .eq("shop_id", shopId)
    .eq("low_stock", true)
    .limit(10);
  const { data: shop } = await admin
    .from("shops")
    .select("name, phone")
    .eq("id", shopId)
    .maybeSingle();
  if (!products?.length || !shop?.phone) return [];
  const lines = products.map((p) => `${p.name}: ${p.on_hand} left`).join(", ");
  return [
    {
      to: shop.phone,
      purpose: "low_stock",
      body: `Kabo: low stock at ${shop.name} — ${lines}.`,
    },
  ];
}

export async function composeDailySummary(shopId: string): Promise<Composed[]> {
  const admin = serviceClient();
  const { data: shop } = await admin
    .from("shops")
    .select("name, phone")
    .eq("id", shopId)
    .maybeSingle();
  if (!shop) return [];

  const today = new Date().toISOString().slice(0, 10);
  const { data: sales } = await admin
    .from("sales")
    .select("total_amount")
    .eq("shop_id", shopId)
    .eq("status", "completed")
    .gte("sold_at", today);
  const { data: expenses } = await admin
    .from("expenses")
    .select("amount")
    .eq("shop_id", shopId)
    .eq("incurred_on", today);

  const revenue = (sales ?? []).reduce((s, r) => s + Number(r.total_amount), 0);
  const spent = (expenses ?? []).reduce((s, r) => s + Number(r.amount), 0);
  const body =
    `Kabo daily summary (${shop.name}): ` +
    `sales KES ${revenue.toFixed(2)}, ` +
    `expenses KES ${spent.toFixed(2)}, ` +
    `net KES ${(revenue - spent).toFixed(2)}.`;
  return shop.phone ? [{ to: shop.phone, purpose: "daily_summary", body }] : [];
}

export async function sendAndLog(
  shopId: string,
  messages: Composed[],
): Promise<Array<{ to: string; status: string }>> {
  const admin = serviceClient();
  const results: Array<{ to: string; status: string }> = [];
  for (const m of messages) {
    const form = new URLSearchParams({
      username: Deno.env.get("AFRICASTALKING_USERNAME") ?? "",
      to: m.to,
      message: m.body,
    });
    const res = await fetch("https://api.africastalking.com/version1/messaging", {
      method: "POST",
      headers: {
        apiKey: Deno.env.get("AFRICASTALKING_API_KEY") ?? "",
        "Content-Type": "application/x-www-form-urlencoded",
        Accept: "application/json",
      },
      body: form,
    });
    const ok = res.ok;
    const parsed = await res.json().catch(() => ({}));
    await admin.from("outbound_messages").insert({
      shop_id: shopId,
      to_phone: m.to,
      body: m.body,
      purpose: m.purpose,
      status: ok ? "sent" : "failed",
      provider_ref: parsed?.["SMSMessageData"]?.["Recipients"]?.[0]?.["messageId"] ?? null,
      cost_estimate: SMS_COST_ESTIMATE,
    });
    results.push({ to: m.to, status: ok ? "sent" : "failed" });
  }
  return results;
}
