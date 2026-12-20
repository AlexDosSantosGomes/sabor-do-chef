using System.Globalization;
using System.Text;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace SaborDoChef.WindowsPrinter;

internal static class ReceiptBuilder
{
    private static readonly Encoding PrinterEncoding = Encoding.GetEncoding(860);
    private static string S(JsonNode? n, string fallback = "") => n?.ToString() ?? fallback;
    private static int I(JsonNode? n) => int.TryParse(S(n), out var v) ? v : 0;
    private static string Money(int cents) => "R$ " + (cents / 100m).ToString("N2", CultureInfo.GetCultureInfo("pt-BR"));
    private static string Date(string? value) => DateTimeOffset.TryParse(value, out var d)
        ? d.ToOffset(TimeSpan.FromHours(-3)).ToString("dd/MM/yyyy 'às' HH:mm", CultureInfo.GetCultureInfo("pt-BR"))
        : "Data e horário não disponíveis";
    private static byte[] Encode(string text) => PrinterEncoding.GetBytes(text);
    private static string CleanItemNotes(string value) => Regex.Replace(value, @"Prato\s*\d+\s*:\s*", "", RegexOptions.IgnoreCase).Trim();

    // Replica PrinterText.encodeKitchen do APK: fonte A ampliada, com observações
    // por prato em maiúsculas e negrito, sem ampliar a largura da bobina.
    private const string NoteStart = "\\u0001";
    private const string NoteEnd = "\\u0002";
    private static byte[] EncodeKitchen(string text)
    {
        using var output = new MemoryStream();
        output.Write(new byte[] { 0x1D, 0x21, 0x01 });
        var position = 0;
        while (position < text.Length)
        {
            var noteStart = text.IndexOf(NoteStart, position, StringComparison.Ordinal);
            if (noteStart < 0)
            {
                output.Write(Encode(text[position..]));
                break;
            }
            output.Write(Encode(text[position..noteStart]));
            var contentStart = noteStart + NoteStart.Length;
            var noteEnd = text.IndexOf(NoteEnd, contentStart, StringComparison.Ordinal);
            if (noteEnd < 0)
            {
                output.Write(Encode(text[noteStart..]));
                break;
            }
            output.Write(new byte[] { 0x1B, 0x45, 0x01 });
            output.Write(Encode(text[contentStart..noteEnd].ToUpper(new CultureInfo("pt-BR"))));
            output.Write(new byte[] { 0x1B, 0x45, 0x00 });
            position = noteEnd + NoteEnd.Length;
        }
        output.Write(new byte[] { 0x1D, 0x21, 0x00, 0x1B, 0x45, 0x00 });
        return output.ToArray();
    }

    private static string PaymentLabel(string value, string suffix = "")
    {
        var normalized = value.Trim().ToUpperInvariant();
        return normalized switch
        {
            "CASH" or "DINHEIRO" => "DINHEIRO" + suffix,
            "CARD" or "CARTAO" or "CARTÃO" => "CARTÃO" + suffix,
            "PIX" => "PIX" + suffix,
            "" => "NÃO INFORMADO",
            _ => value.Replace("_", " ").ToUpperInvariant() + suffix
        };
    }
    // Mesma inicialização do Android: ESC @ + seleção da página PC860 (ESC t 3).
    private static readonly byte[] Init = { 0x1B, 0x40, 0x1B, 0x74, 0x03 };
    private static readonly byte[] Cut = { 0x1B, 0x64, 0x03, 0x1D, 0x56, 0x00 };

    public static byte[] Build(JsonObject job)
    {
        var type = S(job["job_type"]);
        using var output = new MemoryStream();
        output.Write(Init);
        if (type == "DAILY_CLOSE")
        {
            output.Write(new byte[] { 0x1B, 0x61, 0x01, 0x1D, 0x21, 0x11 });
            output.Write(Encode("FECHAMENTO DE CAIXA\n"));
            output.Write(new byte[] { 0x1D, 0x21, 0x00, 0x1B, 0x61, 0x00 });
            output.Write(Encode(DailyClose(job["report"] as JsonObject)));
        }
        else if (type == "TAB_CLOSE")
        {
            var tab = TabClose(job);
            output.Write(new byte[] { 0x1B, 0x61, 0x01, 0x1D, 0x21, 0x33 });
            output.Write(Encode("MESA " + S(job["order"]?["table_number"], "N/I") + "\n"));
            output.Write(new byte[] { 0x1D, 0x21, 0x00 });
            output.Write(Encode(tab));
        }
        else
        {
            var order = job["order"] as JsonObject ?? new();
            var orderType = S(order["order_type"]);
            if (orderType == "DELIVERY")
            {
                output.Write(EncodeKitchen(OrderCopy(job, "VIA DO CAIXA", "DELIVERY")));
                output.Write(Cut);
                output.Write(EncodeKitchen(OrderCopy(job, "VIA DO MOTOBOY", "DELIVERY")));
            }
            else if (orderType == "PICKUP")
                output.Write(EncodeKitchen(OrderCopy(job, "COMANDA DE PEDIDO", "PICKUP")));
            else
            {
                output.Write(new byte[] { 0x1B, 0x61, 0x01, 0x1D, 0x21, 0x33 });
                output.Write(Encode("MESA " + S(order["table_number"], "N/I") + "\n"));
                output.Write(new byte[] { 0x1D, 0x21, 0x00 });
                output.Write(EncodeKitchen(OrderCopy(job, "PEDIDO DO SALÃO", "SALAO")));
            }
        }
        output.Write(Cut);
        return output.ToArray();
    }

    private static string OrderCopy(JsonObject job, string title, string kind)
    {
        var o = job["order"] as JsonObject ?? new();
        var items = job["items"] as JsonArray ?? new();
        var acc = job["accompaniments"] as JsonArray ?? new();
        var total = I(o["total_cents"]);
        var changeFor = I(o["change_for_cents"]);
        var hasChange = S(o["needs_change"]).Equals("true", StringComparison.OrdinalIgnoreCase) || changeFor > total;
        var rawPayment = S(o["payment_method"]);
        var payment = kind switch
        {
            "DELIVERY" => PaymentLabel(rawPayment, " NA ENTREGA"),
            "PICKUP" => PaymentLabel(rawPayment),
            _ => PaymentLabel(rawPayment)
        };

        var b = new StringBuilder();
        if (kind == "DELIVERY") b.AppendLine(title);
        else if (kind == "PICKUP") b.AppendLine("================================").AppendLine("              RETIRADA").AppendLine("================================");
        else b.AppendLine("PEDIDO DO SALÃO").AppendLine("================================");
        if (kind == "DELIVERY") b.AppendLine("--------------------------------");
        b.AppendLine($"PEDIDO Nº {S(o["order_number"], "N/I")}");
        if (kind == "PICKUP")
        {
            var dt = DateTimeOffset.TryParse(S(o["created_at"]), out var parsed) ? parsed.ToOffset(TimeSpan.FromHours(-3)) : (DateTimeOffset?)null;
            b.AppendLine("Data: " + (dt?.ToString("dd/MM/yyyy") ?? "Data não disponível"));
            b.AppendLine("Horário do pedido: " + (dt?.ToString("HH:mm") ?? "Horário não disponível"));
            b.AppendLine("Cliente: " + S(o["customer_name"], "Não informado"));
            b.AppendLine("Telefone: " + S(o["customer_phone"], "Não informado"));
        }
        else if (kind == "DELIVERY")
        {
            b.AppendLine($"DATA/HORA: {Date(S(o["created_at"]))}");
            b.AppendLine($"CLIENTE: {S(o["customer_name"], "Não informado")}");
            b.AppendLine($"TELEFONE: {S(o["customer_phone"], "Não informado")}");
            b.AppendLine($"ENDEREÇO: {S(o["delivery_address"], "Não informado")}");
            b.AppendLine($"PAGAMENTO: {payment}");
            b.AppendLine($"TOTAL: {Money(total)}");
        }
        else
        {
            b.AppendLine($"CLIENTE: {S(o["customer_name"], "Não informado")}");
            b.AppendLine($"DATA/HORA: {Date(S(o["created_at"]))}");
            b.AppendLine($"PAGAMENTO INFORMADO: {payment}");
        }
        if (kind != "DELIVERY" && kind != "SALAO") b.AppendLine("Observação: " + S(o["customer_notes"]));
        if (kind == "SALAO" && hasChange)
            b.AppendLine($"VAI PAGAR COM: {Money(changeFor)}").AppendLine($"TROCO A DEVOLVER: {Money(changeFor-total)}");
        if (kind == "DELIVERY" && hasChange)
            b.AppendLine($"VAI PAGAR COM: {Money(changeFor)}").AppendLine($"TROCO: {Money(changeFor-total)}");
        var notes = S(o["customer_notes"]);
        if ((kind == "DELIVERY" || kind == "SALAO") && !string.IsNullOrWhiteSpace(notes) && notes != "null")
            b.AppendLine(kind == "DELIVERY" ? "OBSERVAÇÃO DO CLIENTE: " + notes : "OBSERVAÇÃO: " + notes);
        b.AppendLine("--------------------------------").AppendLine(kind == "PICKUP" ? "PRODUTOS" : "ITENS DO PEDIDO");
        foreach (var item in items.OfType<JsonObject>())
        {
            var id = S(item["id"]); var qty = I(item["quantity"]);
            var line = $"{qty}x {S(item["product_name_snapshot"])} - {Money(I(item["unit_price_cents"])*qty)}";
            b.AppendLine(line);
            foreach (var a in acc.OfType<JsonObject>().Where(x => S(x["order_item_id"]) == id))
                b.AppendLine("  + " + S(a["accompaniment_name"]));
            var itemNotes = CleanItemNotes(S(item["notes"]));
            if (!string.IsNullOrWhiteSpace(itemNotes) && itemNotes != "null")
                b.AppendLine("  " + NoteStart + "(Obs.: " + itemNotes + ")" + NoteEnd);
        }
        if (kind == "PICKUP" && hasChange)
            b.AppendLine("--------------------------------").AppendLine($"Vai pagar com: {Money(changeFor)}").AppendLine($"Troco: {Money(changeFor-total)}");
        if (kind != "DELIVERY") b.AppendLine("--------------------------------").AppendLine(kind == "SALAO" ? $"TOTAL: {Money(total)}" : $"TOTAL {Money(total)}");
        if (kind == "SALAO") b.AppendLine("PAGAMENTO SERÁ REALIZADO NO CAIXA");
        else if (kind == "PICKUP") b.AppendLine($"FORMA DE PAGAMENTO: {payment}").AppendLine("PAGAMENTO NA RETIRADA");
        b.AppendLine("--------------------------------").AppendLine().AppendLine();
        return b.ToString();
    }

    private static string TabClose(JsonObject job)
    {
        var order = job["order"] as JsonObject ?? new();
        var orders = job["orders"] as JsonArray ?? new();
        var items = job["items"] as JsonArray ?? new();
        var acc = job["accompaniments"] as JsonArray ?? new();
        var payment = S(order["payment_method"]).ToUpperInvariant() switch
        {
            "DINHEIRO" => "DINHEIRO", "PIX" => "PIX", "CARTAO" => "CARTÃO",
            _ => S(order["payment_method"], "NÃO INFORMADO")
        };
        var b = new StringBuilder().AppendLine("SABOR DO CHEF").AppendLine("================================")
            .AppendLine("FECHAMENTO DA CONTA").AppendLine("FECHADA EM: " + Date(S(order["created_at"])))
            .AppendLine("PEDIDOS NA COMANDA: " + S(order["order_count"], "0")).AppendLine("--------------------------------")
            .AppendLine("ITENS CONSUMIDOS");
        foreach (var ord in orders.OfType<JsonObject>())
        {
            b.AppendLine("PEDIDO Nº " + S(ord["order_number"]));
            foreach (var item in items.OfType<JsonObject>().Where(x => S(x["order_id"]) == S(ord["id"])))
            {
                var id = S(item["id"]); var qty = I(item["quantity"]);
                b.AppendLine($"{qty}x {S(item["product_name_snapshot"])} — {Money(I(item["unit_price_cents"])*qty)}");
                foreach (var a in acc.OfType<JsonObject>().Where(x => S(x["order_item_id"]) == id)) b.AppendLine("  + " + S(a["accompaniment_name"]));
                var note = CleanItemNotes(S(item["notes"])); if (!string.IsNullOrWhiteSpace(note) && note != "null") b.AppendLine("  Obs.: " + note);
            }
            var notes = S(ord["customer_notes"]); if (!string.IsNullOrWhiteSpace(notes) && notes != "null") b.AppendLine("Obs.: " + notes);
        }
        return b.AppendLine("--------------------------------").AppendLine("FORMA DE PAGAMENTO: " + payment)
            .AppendLine("TOTAL PAGO: " + Money(I(order["total_cents"]))).AppendLine("CONTA ENCERRADA")
            .AppendLine("--------------------------------").AppendLine().AppendLine().ToString();
    }

    private static string DailyClose(JsonObject? report)
    {
        report ??= new();
        var modalities = report["modality_totals"] as JsonObject ?? new();
        var totals = report["payment_totals"] as JsonObject ?? new();
        var total = I(report["total_cents"]);
        var received = I(report["received_total_cents"]);
        var pending = I(report["pending_salon_total_cents"]);
        var pendingCount = I(report["pending_salon_count"]);
        var deletionAudit = report["deletion_audit"] as JsonObject ?? new();
        var deletedCount = I(deletionAudit["deleted_orders_count"]);
        var deletedTotal = I(deletionAudit["deleted_orders_total_cents"]);
        var verifiedDeletedCount = I(deletionAudit["verified_deleted_orders_count"]);
        var unverifiedDeletedCount = I(deletionAudit["unverified_deleted_orders_count"]);
        var date = S(report["report_date"]);
        if (DateTime.TryParseExact(date, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out var parsed))
            date = parsed.ToString("dd/MM/yyyy");
        var b = new StringBuilder().AppendLine("SABOR DO CHEF").AppendLine("================================")
            .AppendLine("FECHAMENTO DIARIO DO CAIXA").AppendLine("DATA: " + date).AppendLine("================================")
            .AppendLine("VENDAS POR MODALIDADE")
            .AppendLine("DELIVERY: " + Money(I(modalities["delivery"])))
            .AppendLine("SALAO: " + Money(I(modalities["salon"])))
            .AppendLine("RETIRADA: " + Money(I(modalities["pickup"])))
            .AppendLine("--------------------------------").AppendLine("RECEBIMENTOS POR PAGAMENTO")
            .AppendLine("PIX: " + Money(I(totals["pix"])))
            .AppendLine("CARTÃO: " + Money(I(totals["card"])))
            .AppendLine("DINHEIRO: " + Money(I(totals["cash"])));
        if (I(totals["other"]) > 0) b.AppendLine("OUTROS: " + Money(I(totals["other"])));
        b.AppendLine("--------------------------------").AppendLine("TOTAL DE VENDAS: " + Money(total))
            .AppendLine("TOTAL RECEBIDO: " + Money(received));
        if (pendingCount > 0) b.AppendLine($"SALAO PENDENTE: {Money(pending)} ({pendingCount} pedido(s))");
        b.AppendLine("--------------------------------").AppendLine("CONFERENCIA DE EXCLUSOES")
            .AppendLine($"EXCLUIDOS FORA DAS VENDAS: {deletedCount} ({Money(deletedTotal)})")
            .AppendLine($"EXCLUIDOS CONFERIDOS: {verifiedDeletedCount}");
        if (unverifiedDeletedCount > 0)
            b.AppendLine($"ATENCAO: {unverifiedDeletedCount} EXCLUSAO(OES) NAO CONFERIDA(S)");
        return b.AppendLine("================================").AppendLine("SABOR DO CHEF").AppendLine().AppendLine().ToString();
    }
}
