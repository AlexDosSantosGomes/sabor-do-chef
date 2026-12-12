using System.Net.Http;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace SaborDoChef.WindowsPrinter;

public sealed class PrinterConfig
{
    public string SupabaseUrl { get; set; } = "https://enakuleybfvzqurrttwl.supabase.co";
    public string PublishableKey { get; set; } = "sb_publishable_JnYedcVNm6Q2tao49qaYzQ_qxjelyqA";
    public string DeviceToken { get; set; } = "";
    public string PrinterName { get; set; } = "";
    public bool AutoStartWithWindows { get; set; } = true;
}

public sealed class PrinterAgent : IDisposable
{
    private const string ApiPath = "/functions/v1/printer-device-api";
    private const string Topic = "realtime:printer-queue";
    private readonly PrinterConfig _config;
    private readonly HttpClient _http = new();
    private readonly SemaphoreSlim _signal = new(0, 1);
    private readonly string _ackPath = Path.Combine(AppContext.BaseDirectory, "pending-ack.json");
    private ClientWebSocket? _socket;
    private volatile bool _realtimeConnected;
    private volatile bool _running = true;

    public event Action<string>? StatusChanged;
    private void ReportStatus(string value) => StatusChanged?.Invoke(value);

    public PrinterAgent(PrinterConfig config)
    {
        _config = config;
        _http.BaseAddress = new Uri(config.SupabaseUrl.TrimEnd('/') + ApiPath);
        _http.Timeout = TimeSpan.FromSeconds(20);
        _http.DefaultRequestHeaders.Add("x-device-token", config.DeviceToken);
    }

    public async Task RunAsync()
    {
        Console.WriteLine("Sabor do Chef — Central Windows iniciada.");
        Console.WriteLine("Impressora: " + _config.PrinterName);
        ReportStatus("Central iniciada. Conectando ao Sabor do Chef…");
        var realtime = RealtimeLoopAsync();
        try
        {
            while (_running)
            {
                try
                {
                    if (File.Exists(_ackPath))
                    {
                        var pending = JsonNode.Parse(await File.ReadAllTextAsync(_ackPath));
                        var id = pending?["job_id"]?.GetValue<string>();
                        if (!string.IsNullOrWhiteSpace(id))
                        {
                            if (await CompleteAsync(id)) File.Delete(_ackPath);
                            else await Task.Delay(8000);
                            continue;
                        }
                        File.Delete(_ackPath);
                    }

                    var response = await PostAsync(new { action = "claim" });
                    if (response["error"] is not null) throw new InvalidOperationException(response["error"]!.ToString());
                    var job = response["job"] as JsonObject;
                    if (job is null || job.Count == 0)
                    {
                        var retryMs = GetRetryDelay(response["retry_at"]?.ToString());
                        if (_realtimeConnected)
                        {
                            if (retryMs.HasValue) await WaitSignalAsync(retryMs.Value);
                            else await WaitSignalAsync(Timeout.Infinite);
                        }
                        else await WaitSignalAsync(Math.Min(retryMs ?? 15000, 15000));
                        continue;
                    }

                    var jobId = job["id"]?.ToString() ?? throw new InvalidOperationException("Tarefa sem identificador.");
                    try
                    {
                        var bytes = ReceiptBuilder.Build(job);
                        WindowsRawPrinter.Send(_config.PrinterName, bytes);
                        await File.WriteAllTextAsync(_ackPath, JsonSerializer.Serialize(new { job_id = jobId }));
                        if (await CompleteAsync(jobId)) File.Delete(_ackPath);
                    }
                    catch (Exception ex)
                    {
                        ReportStatus("Falha ao imprimir. Verifique se a impressora está ligada e conectada ao Windows.");
                        Console.Error.WriteLine($"Falha na impressão {jobId}: {ex.Message}");
                        try { await PostAsync(new { action = "fail", job_id = jobId, error = ex.Message }); } catch { }
                        await Task.Delay(8000);
                    }
                }
                catch (Exception ex)
                {
                    Console.Error.WriteLine("Falha de comunicação: " + ex.Message);
                    await Task.Delay(10000);
                }
            }
        }
        finally
        {
            _running = false;
            try { _socket?.Abort(); } catch { }
            await realtime;
        }
    }

    private async Task<bool> CompleteAsync(string jobId)
    {
        try
        {
            await PostAsync(new { action = "complete", job_id = jobId });
            Console.WriteLine($"Tarefa {jobId} confirmada no painel.");
            return true;
        }
        catch (Exception ex)
        {
            Console.WriteLine("Impressão enviada; confirmação pendente: " + ex.Message);
            return false;
        }
    }

    private async Task<JsonObject> PostAsync(object body)
    {
        using var content = new StringContent(JsonSerializer.Serialize(body), Encoding.UTF8, "application/json");
        using var response = await _http.PostAsync("", content);
        var raw = await response.Content.ReadAsStringAsync();
        JsonObject json;
        try { json = JsonNode.Parse(raw) as JsonObject ?? new JsonObject(); }
        catch { json = new JsonObject(); }
        if (!response.IsSuccessStatusCode)
            throw new HttpRequestException(json["error"]?.ToString() ?? $"HTTP {(int)response.StatusCode}");
        return json;
    }

    private static int? GetRetryDelay(string? value)
    {
        if (string.IsNullOrWhiteSpace(value) || value == "null" || !DateTimeOffset.TryParse(value, out var at)) return null;
        return (int)Math.Clamp((at - DateTimeOffset.UtcNow).TotalMilliseconds, 1000, 300000);
    }

    private async Task WaitSignalAsync(int milliseconds)
    {
        if (_signal.CurrentCount > 0) await _signal.WaitAsync(0);
        else if (milliseconds == Timeout.Infinite) await _signal.WaitAsync();
        else await _signal.WaitAsync(milliseconds);
    }

    private void Signal()
    {
        if (_signal.CurrentCount == 0) try { _signal.Release(); } catch (SemaphoreFullException) { }
    }

    private async Task RealtimeLoopAsync()
    {
        var delay = 1000;
        while (_running)
        {
            try
            {
                using var socket = new ClientWebSocket();
                _socket = socket;
                var uri = $"{_config.SupabaseUrl.Replace("https://", "wss://").TrimEnd('/')}/realtime/v1/websocket?apikey={Uri.EscapeDataString(_config.PublishableKey)}&vsn=1.0.0";
                await socket.ConnectAsync(new Uri(uri), CancellationToken.None);
                var join = new
                {
                    topic = Topic, @event = "phx_join", @ref = "1",
                    payload = new { config = new { broadcast = new { ack = false, self = false }, presence = new { key = "" }, postgres_changes = Array.Empty<object>(), @private = false } }
                };
                await SendJsonAsync(socket, join);
                var buffer = new byte[8192];
                var joined = false;
                delay = 1000;
                while (_running && socket.State == WebSocketState.Open)
                {
                    using var ms = new MemoryStream();
                    WebSocketReceiveResult result;
                    do
                    {
                        result = await socket.ReceiveAsync(new ArraySegment<byte>(buffer), CancellationToken.None);
                        if (result.MessageType == WebSocketMessageType.Close) throw new WebSocketException("Realtime encerrou a conexão.");
                        ms.Write(buffer, 0, result.Count);
                    } while (!result.EndOfMessage);
                    var msg = JsonNode.Parse(Encoding.UTF8.GetString(ms.ToArray())) as JsonObject;
                    var evt = msg?["event"]?.ToString();
                    if (evt == "phx_reply" && msg?["payload"]?["status"]?.ToString() == "ok")
                    {
                        if (!joined)
                        {
                            joined = true; _realtimeConnected = true; Signal();
                            ReportStatus("CONECTADA — impressora pronta para receber pedidos.");
                            Console.WriteLine("Realtime conectado; aguardando avisos sem consultas periódicas.");
                            _ = HeartbeatLoopAsync(socket);
                        }
                    }
                    else if (evt == "broadcast" && msg?["payload"]?["event"]?.ToString() == "queue_changed") Signal();
                    else if (evt is "phx_error" or "phx_close") throw new WebSocketException("Canal Realtime fechado.");
                }
            }
            catch (Exception ex)
            {
                _realtimeConnected = false;
                Signal();
                if (_running)
                {
                    ReportStatus("Reconectando ao Sabor do Chef automaticamente…");
                    Console.WriteLine("Realtime desconectado; recuperação limitada ativa: " + ex.Message);
                }
            }
            finally { _realtimeConnected = false; _socket = null; }
            if (_running) { await Task.Delay(delay); delay = Math.Min(delay * 2, 60000); }
        }
    }


    private async Task HeartbeatLoopAsync(ClientWebSocket socket)
    {
        while (_running && socket.State == WebSocketState.Open)
        {
            await Task.Delay(TimeSpan.FromSeconds(25));
            if (!_running || socket.State != WebSocketState.Open) break;
            try
            {
                await SendJsonAsync(socket, new { topic = "phoenix", @event = "heartbeat", payload = new { }, @ref = Guid.NewGuid().ToString("N") });
            }
            catch { break; }
        }
    }

    private static async Task SendJsonAsync(ClientWebSocket socket, object value)
    {
        var bytes = Encoding.UTF8.GetBytes(JsonSerializer.Serialize(value));
        await socket.SendAsync(bytes, WebSocketMessageType.Text, true, CancellationToken.None);
    }

    public void Dispose()
    {
        _running = false;
        try { _socket?.Abort(); } catch { }
        _http.Dispose(); _signal.Dispose();
    }
}
