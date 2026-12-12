using System.Drawing;
using System.Drawing.Printing;
using System.Text.Json;
using System.Windows.Forms;

namespace SaborDoChef.WindowsPrinter;

public sealed class MainForm : Form
{
    private readonly ComboBox _printers = new() { DropDownStyle = ComboBoxStyle.DropDownList, Width = 390 };
    private readonly TextBox _token = new() { Width = 390, UseSystemPasswordChar = true };
    private readonly Label _status = new() { AutoSize = true, Text = "Pronto para configurar." };
    private readonly Button _save = new() { Text = "Salvar configuração", AutoSize = true };
    private readonly Button _test = new() { Text = "Imprimir teste USB", AutoSize = true };
    private readonly Button _start = new() { Text = "Conectar ao Sabor do Chef", AutoSize = true };
    private readonly string _configPath = Path.Combine(AppContext.BaseDirectory, "printer-config.json");
    private PrinterAgent? _agent;
    private Task? _agentTask;

    public MainForm()
    {
        Text = "Sabor do Chef — Central de Impressão";
        StartPosition = FormStartPosition.CenterScreen;
        MinimumSize = new Size(570, 440);
        Size = new Size(640, 500);
        Font = new Font("Segoe UI", 10);
        BackColor = Color.White;

        var root = new TableLayoutPanel { Dock = DockStyle.Fill, Padding = new Padding(22), ColumnCount = 1, RowCount = 10, AutoScroll = true };
        root.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        Controls.Add(root);

        var heading = new Label { Text = "SABOR DO CHEF", Font = new Font("Segoe UI", 20, FontStyle.Bold), ForeColor = Color.Firebrick, AutoSize = true };
        root.Controls.Add(heading);
        root.Controls.Add(new Label { Text = "Central de impressão para Windows 10/11", AutoSize = true, ForeColor = Color.DimGray });
        root.Controls.Add(new Label { Text = "1. Escolha a impressora térmica instalada no Windows", AutoSize = true, Padding = new Padding(0, 14, 0, 4) });
        root.Controls.Add(_printers);
        root.Controls.Add(new Label { Text = "2. Token do dispositivo (cole somente após parear no painel administrativo)", AutoSize = true, Padding = new Padding(0, 14, 0, 4) });
        root.Controls.Add(_token);
        var actions = new FlowLayoutPanel { AutoSize = true, FlowDirection = FlowDirection.LeftToRight, WrapContents = true, Padding = new Padding(0, 14, 0, 4) };
        actions.Controls.AddRange(new Control[] { _save, _test, _start });
        root.Controls.Add(actions);
        root.Controls.Add(new Label { Text = "Status", Font = new Font("Segoe UI", 10, FontStyle.Bold), AutoSize = true, Padding = new Padding(0, 14, 0, 2) });
        root.Controls.Add(_status);
        root.Controls.Add(new Label { Text = "O teste USB imprime apenas uma página de teste. A conexão com a fila real só começa quando você clicar em Conectar.", AutoSize = true, MaximumSize = new Size(550, 0), ForeColor = Color.DimGray, Padding = new Padding(0, 18, 0, 0) });

        _save.Click += (_, _) => SaveConfig();
        _test.Click += (_, _) => TestPrinter();
        _start.Click += async (_, _) => await StartAgentAsync();
        LoadPrinters();
        LoadConfig();
        FormClosing += (_, _) => { _agent?.Dispose(); };
    }

    private void LoadPrinters()
    {
        _printers.Items.Clear();
        foreach (string printer in PrinterSettings.InstalledPrinters) _printers.Items.Add(printer);
        if (_printers.Items.Count > 0) _printers.SelectedIndex = 0;
        else _status.Text = "Nenhuma impressora instalada foi encontrada no Windows.";
    }

    private void LoadConfig()
    {
        try
        {
            if (!File.Exists(_configPath))
            {
                File.WriteAllText(_configPath, JsonSerializer.Serialize(new PrinterConfig(), new JsonSerializerOptions { WriteIndented = true }));
                _status.Text = "Configuração inicial criada. Escolha a impressora e salve.";
                return;
            }
            var cfg = JsonSerializer.Deserialize<PrinterConfig>(File.ReadAllText(_configPath)) ?? new PrinterConfig();
            if (!string.IsNullOrWhiteSpace(cfg.PrinterName) && _printers.Items.Contains(cfg.PrinterName)) _printers.SelectedItem = cfg.PrinterName;
            _token.Text = cfg.DeviceToken;
            _status.Text = "Configuração carregada. Faça o teste USB antes de conectar.";
        }
        catch (Exception ex) { _status.Text = "Não foi possível ler a configuração: " + ex.Message; }
    }

    private PrinterConfig CurrentConfig()
    {
        var cfg = File.Exists(_configPath)
            ? JsonSerializer.Deserialize<PrinterConfig>(File.ReadAllText(_configPath)) ?? new PrinterConfig()
            : new PrinterConfig();
        cfg.PrinterName = _printers.SelectedItem?.ToString() ?? "";
        cfg.DeviceToken = _token.Text.Trim();
        return cfg;
    }

    private void SaveConfig()
    {
        if (_printers.SelectedItem is null) { _status.Text = "Instale ou selecione a impressora no Windows primeiro."; return; }
        try
        {
            File.WriteAllText(_configPath, JsonSerializer.Serialize(CurrentConfig(), new JsonSerializerOptions { WriteIndented = true }));
            _status.Text = "Configuração salva com segurança nesta pasta.";
        }
        catch (Exception ex) { _status.Text = "Erro ao salvar: " + ex.Message; }
    }

    private void TestPrinter()
    {
        if (_printers.SelectedItem is null) { _status.Text = "Nenhuma impressora selecionada."; return; }
        try
        {
            var bytes = new List<byte> { 0x1B, 0x40, 0x1B, 0x74, 0x03 };
            bytes.AddRange(System.Text.Encoding.GetEncoding(860).GetBytes("\nSABOR DO CHEF\nTESTE DE IMPRESSORA USB\nWindows conectado à impressora.\n\n\n"));
            bytes.AddRange(new byte[] { 0x1D, 0x56, 0x00 });
            WindowsRawPrinter.Send(_printers.SelectedItem.ToString()!, bytes.ToArray());
            _status.Text = "Teste enviado ao Windows. Confira se saiu papel na impressora.";
        }
        catch (Exception ex) { _status.Text = "Falha no teste USB: " + ex.Message; }
    }

    private async Task StartAgentAsync()
    {
        if (_agentTask is { IsCompleted: false }) { _status.Text = "A central já está conectada."; return; }
        var cfg = CurrentConfig();
        if (string.IsNullOrWhiteSpace(cfg.PrinterName)) { _status.Text = "Selecione uma impressora."; return; }
        if (string.IsNullOrWhiteSpace(cfg.DeviceToken) || cfg.DeviceToken.Length < 32)
        {
            _status.Text = "Falta o token. Faça o pareamento no painel administrativo e cole o token aqui.";
            return;
        }
        SaveConfig();
        _agent = new PrinterAgent(cfg);
        _start.Enabled = false;
        _status.Text = "Conectando ao Sabor do Chef…";
        _agentTask = Task.Run(() => _agent.RunAsync());
        await Task.Delay(1200);
        _status.Text = "Central iniciada. Mantenha este aplicativo aberto para receber impressões.";
    }
}
