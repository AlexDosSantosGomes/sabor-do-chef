using System.Text;
using System.Text.Json;
using SaborDoChef.WindowsPrinter;

Encoding.RegisterProvider(CodePagesEncodingProvider.Instance);
var configPath = Path.Combine(AppContext.BaseDirectory, "printer-config.json");
if (!File.Exists(configPath))
{
    File.WriteAllText(configPath, JsonSerializer.Serialize(new PrinterConfig(), new JsonSerializerOptions { WriteIndented = true }));
    Console.WriteLine("Arquivo printer-config.json criado. Preencha o token do dispositivo e o nome da impressora.");
    return;
}
var config = JsonSerializer.Deserialize<PrinterConfig>(File.ReadAllText(configPath)) ?? new PrinterConfig();
if (string.IsNullOrWhiteSpace(config.DeviceToken) || config.DeviceToken.Length < 32)
{
    Console.WriteLine("Token do dispositivo não configurado. Faça o pareamento pelo painel administrativo antes de iniciar.");
    return;
}
if (string.IsNullOrWhiteSpace(config.PrinterName))
{
    Console.WriteLine("Informe em printer-config.json o nome exato da impressora instalada no Windows.");
    return;
}
using var agent = new PrinterAgent(config);
await agent.RunAsync();
