// POST /functions/v1/receipt-render — render an issued receipt.
//
// Requires the caller's access token: Authorization: Bearer <access_token>
// Body: { "receipt_id": "…", "format": "html" | "escpos" | "pdf" }
//
//   html   -> print-ready HTML (58mm/80mm page) for the browser
//   escpos -> base64 ESC/POS byte stream for thermal receipt printers
//   pdf    -> not yet enabled (print the HTML to PDF); returns 501
//
// Rendering is presentation only: the document data comes from the
// immutable receipts.snapshot, so a reprint years later is identical.
import { handleOptions } from "../_shared/cors.ts";
import {
  bearerToken,
  failure,
  readJson,
  route,
  success,
  ApiFailure,
} from "../_shared/http.ts";
import { requireString } from "../_shared/validate.ts";
import { userClient } from "../_shared/supabase.ts";
import {
  renderEscPos,
  renderHtml,
  type ReceiptRow,
} from "../_shared/receipt.ts";

Deno.serve((req) => {
  if (req.method === "OPTIONS") return handleOptions();

  return route(req, async () => {
    if (req.method !== "POST") {
      return failure("method_not_allowed", "Use POST", 405);
    }

    const token = bearerToken(req);
    if (!token) {
      throw new ApiFailure(
        "unauthorized",
        "Authorization: Bearer <access_token> header is required",
        401,
      );
    }

    const body = await readJson(req);
    const receiptId = requireString(body, "receipt_id", { max: 64 });
    const format = requireString(body, "format", { max: 10 });

    // RLS-scoped client: members can only render their own shop's receipts.
    const db = userClient(token);
    const { data: receipt, error } = await db
      .from("receipts")
      .select(
        "id, receipt_type, receipt_number, snapshot, " +
          "template:receipt_templates(name, config, language, paper_width_mm)",
      )
      .eq("id", receiptId)
      .maybeSingle();

    if (error) return failure("lookup_failed", error.message, 400);
    if (!receipt) {
      return failure(
        "receipt_not_found",
        "Receipt not found or not visible to you",
        404,
      );
    }

    const row = {
      ...(receipt as unknown as Omit<ReceiptRow, "template">),
      template: Array.isArray(receipt.template)
        ? (receipt.template[0] ?? null)
        : (receipt.template ?? null),
    } as ReceiptRow;

    switch (format) {
      case "html":
        return new Response(renderHtml(row), {
          headers: {
            "Access-Control-Allow-Origin": "*",
            "Access-Control-Allow-Headers":
              "authorization, x-client-info, apikey, content-type",
            "Content-Type": "text/html; charset=utf-8",
          },
        });
      case "escpos": {
        const bytes = renderEscPos(row);
        let binary = "";
        for (const b of bytes) binary += String.fromCharCode(b);
        return success({
          receipt_id: receiptId,
          format: "escpos",
          paper_width_mm: row.template?.paper_width_mm ?? 80,
          bytes_base64: btoa(binary),
          bytes_length: bytes.length,
        });
      }
      case "pdf":
        return failure(
          "pdf_not_enabled",
          "PDF rendering is not enabled yet — print the HTML output to PDF " +
            "from the browser for now",
          501,
        );
      default:
        throw new ApiFailure(
          "bad_request",
          "format must be html, escpos or pdf",
          400,
        );
    }
  });
});
