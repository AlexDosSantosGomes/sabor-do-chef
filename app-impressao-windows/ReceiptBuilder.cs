using System.Globalization;
using System.Text;
using System.Text.Json.Nodes;

namespace SaborDoChef.WindowsPrinter;

internal static class ReceiptBuilder
{
    private static readonly Encoding PrinterEncoding = Encoding.GetEncoding(860);
    private static string S(JsonNode? n, string fallback = "") => n?.ToString() ?? fallback;
    private static int I(JsonNode? n) => int.TryParse(S(n), out var v) ? v : 0;
    private static string Money(int cents) => (cents / 100m).ToString("C", CultureInfo.GetCultureInfo("pt-BR"));
    private static string Date(string? value) => DateTimeOffset.TryParse(value, out var d) ? d.ToOffset(TimeSpan.FromHours(-3)).ToString("dd/MM/yyyy 'às' HH:mm") : "Data não disponível";
    private static byte[] Encode(string text) => PrinterEncoding.GetBytes(text);
    private static readonly byte[] Init = { 0x1B, 0x40 };
    private static readonly byte[] Cut = { 0x1B, 0x64, 0x03, 0x1D, 0x56, 0x00 };

    public static byte[] Build(JsonObject job)
    {
        var type = S(job["job_type"]);
        var text = type switch
        {
            "DAILY_CLOSE" => DailyClose(job["report"] as JsonObject),
            "TAB_CLOSE" => TabClose(job),
            _ => Order(job)
        };
        using var output = new MemoryStream();
        output.Write(Init);
        output.Write(Encode(text));
        output.Write(Cut);
        return output.ToArray();
    }

    private static string Order(JsonObject job)
    {
        var o = job["order"] as JsonObject ?? new();
        var items = job["items"] as JsonArray ?? new();
        var acc = job["accompaniments"] as JsonArray ?? new();
        var type = S(o["order_type"]);
        var salon = type == "SALAO";
        var pickup = type == "PICKUP";
        var b = new StringBuilder();
        b.AppendLine("SABOR DO CHEF").AppendLine(salon ? "PEDIDO DO SALÃO" : pickup ? "COMANDA DE PEDIDO" : "PEDIDO PARA ENTREGA")
         .AppendLine("================================");
        if (salon) b.AppendLine($"MESA {S(o["table_number"], "N/I")}").AppendLine("--------------------------------");
        b.AppendLine($"PEDIDO Nº {S(o["order_number"], "N/I")}").AppendLine($"CLIENTE: {S(o["customer_name"], "Não informado")}")
         .AppendLine($"DATA/HORA: {Date(S(o["created_at"]))}");
        if (!salon) b.AppendLine($"TELEFONE: {S(o["customer_phone"], "Não informado")}");
        if (!salon && !pickup) b.AppendLine($"ENDEREÇO: {S(o["delivery_address"], "Não informado")}");
        b.AppendLine($"PAGAMENTO: {S(o["payment_method"], "Não informado").ToUpperInvariant()}");
        var total = I(o["total_cents"]); var changeFor = I(o["change_for_cents"]);
        if (changeFor > total) b.AppendLine($"VAI PAGAR COM: {Money(changeFor)}").AppendLine($"TROCO: {Money(changeFor-total)}");
        var notes = S(o["customer_notes"]);
        if (!string.IsNullOrWhiteSpace(notes) && notes != "null") b.AppendLine($"OBSERVAÇÃO: {notes}");
        b.AppendLine("--------------------------------").AppendLine("ITENS DO PEDIDO");
        foreach (var item in items.OfType<JsonObject>())
        {
            var id = S(item["id"]); var qty = I(item["quantity"]);
            b.AppendLine($"{qty}x {S(item["product_name_snapshot"])} - {Money(I(item["unit_price_cents"])*qty)}");
            foreach (var a in acc.OfType<JsonObject>().Where(x => S(x["order_item_id"]) == id))
                b.AppendLine("  + " + S(a["accompaniment_name"]));
            var itemNotes = S(item["notes"]);
            if (!string.IsNullOrWhiteSpace(itemNotes) && itemNotes != "null") b.AppendLine("  Obs.: " + itemNotes);
        }
        b.AppendLine("--------------------------------").AppendLine($"TOTAL: {Money(total)}");
        if (salon) b.AppendLine("PAGAMENTO SERÁ REALIZADO NO CAIXA");
        else if (pickup) b.AppendLine("PAGAMENTO NA RETIRADA");
        else b.AppendLine("PAGAMENTO NA ENTREGA");
        b.AppendLine().AppendLine();
        if (type == "DELIVERY") return b.ToString() + "\n\n===== VIA DO MOTOBOY =====\n\n" + b.ToString();
        return b.ToString();
    }

    private static string TabClose(JsonObject job)
    {
        var order = job["order"] as JsonObject ?? new();
        var orders = job["orders"] as JsonArray ?? new();
        var items = job["items"] as JsonArray ?? new();
        var acc = job["accompaniments"] as JsonArray ?? new();
        var b = new StringBuilder().AppendLine("SABOR DO CHEF").AppendLine("FECHAMENTO DE COMANDA")
            .AppendLine($"MESA {S(order["table_number"], "N/I")}").AppendLine($"PEDIDOS: {S(order["order_count"], "0")}")
            .AppendLine("--------------------------------");
        foreach (var ord in orders.OfType<JsonObject>())
        {
            b.AppendLine($"PEDIDO Nº {S(ord["order_number"])}");
            foreach (var item in items.OfType<JsonObject>().Where(x => S(x["order_id"]) == S(ord["id"])))
            {
                var id = S(item["id"]); var qty = I(item["quantity"]);
                b.AppendLine($"{qty}x {S(item["product_name_snapshot"])} - {Money(I(item["unit_price_cents"])*qty)}");
                foreach (var a in acc.OfType<JsonObject>().Where(x => S(x["order_item_id"]) == id)) b.AppendLine("  + " + S(a["accompaniment_name"]));
            }
            var notes = S(ord["customer_notes"]); if (!string.IsNullOrWhiteSpace(notes) && notes != "null") b.AppendLine("Obs.: " + notes);
        }
        return b.AppendLine("--------------------------------").AppendLine($"TOTAL PAGO: {Money(I(order["total_cents"]))}")
            .AppendLine($"PAGAMENTO: {S(order["payment_method"], "Não informado")}").AppendLine().AppendLine().ToString();
    }

    private static string DailyClose(JsonObject? report)
    {
        report ??= new();
        var b = new StringBuilder().AppendLine("SABOR DO CHEF").AppendLine("FECHAMENTO DIÁRIO")
            .AppendLine($"DATA: {S(report["report_date"])}").AppendLine("--------------------------------");
        foreach (var sale in (report["sales"] as JsonArray ?? new()).OfType<JsonObject>())
            b.AppendLine($"{S(sale["source"])} | PEDIDO {S(sale["order_number"])} | {Money(I(sale["total_cents"]))}");
        b.AppendLine("--------------------------------").AppendLine($"TOTAL VENDAS: {Money(I(report["total_cents"]))}")
         .AppendLine($"TOTAL RECEBIDO: {Money(I(report["received_total_cents"]))}")
         .AppendLine($"PENDENTE SALÃO: {Money(I(report["pending_salon_total_cents"]))}")
         .AppendLine($"DINHEIRO: {Money(I(report["payment_totals"]?["cash"]))}")
         .AppendLine($"PIX: {Money(I(report["payment_totals"]?["pix"]))}")
         .AppendLine($"CARTÃO: {Money(I(report["payment_totals"]?["card"]))}");
        return b.AppendLine().AppendLine().ToString();
    }
}
