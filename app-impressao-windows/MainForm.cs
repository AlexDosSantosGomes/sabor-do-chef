using System.Drawing;
using System.Drawing.Printing;
using System.Text.Json;
using System.Windows.Forms;
using Microsoft.Win32;

namespace SaborDoChef.WindowsPrinter;

public sealed class MainForm : Form
{
    private readonly ComboBox _printers = new() { DropDownStyle = ComboBoxStyle.DropDownList, Width = 390 };
    private readonly TextBox _token = new() { Width = 390, UseSystemPasswordChar = true };
    private readonly Label _status = new() { AutoSize = true, Text = "Pronto para configurar." };
    private readonly Button _save = new() { Text = "Salvar configuração", AutoSize = true };
    private readonly Button _test = new() { Text = "Imprimir teste USB", AutoSize = true };
    private readonly Button _start = new() { Text = "Conectar ao Sabor do Chef", AutoSize = true };
    private readonly CheckBox _autoStart = new() { Text = "Iniciar com o Windows e conectar automaticamente", AutoSize = true, Checked = true };
    private readonly string _configPath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "SaborDoChef", "printer-config.json");
    private PrinterAgent? _agent;
    private Task? _agentTask;
    private string? _configWarning;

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
        root.Controls.Add(_autoStart);
        var actions = new FlowLayoutPanel { AutoSize = true, FlowDirection = FlowDirection.LeftToRight, WrapContents = true, Padding = new Padding(0, 14, 0, 4) };
        actions.Controls.AddRange(new Control[] { _save, _test, _start });
        root.Controls.Add(actions);
        root.Controls.Add(new Label { Text = "Status", Font = new Font("Segoe UI", 10, FontStyle.Bold), AutoSize = true, Padding = new Padding(0, 14, 0, 2) });
        root.Controls.Add(_status);
        root.Controls.Add(new Label { Text = "Depois de salvar o token e a impressora, o aplicativo pode iniciar junto com o Windows e reconectar automaticamente. Faça primeiro o teste USB.", AutoSize = true, MaximumSize = new Size(550, 0), ForeColor = Color.DimGray, Padding = new Padding(0, 18, 0, 0) });

        _save.Click += (_, _) => SaveConfig();
        _test.Click += (_, _) => TestPrinter();
        _start.Click += async (_, _) => await StartAgentAsync();
        LoadPrinters();
        LoadConfig();
        Shown += async (_, _) =>
        {
            var cfg = CurrentConfig();
            if (cfg.AutoStartWithWindows && !string.IsNullOrWhiteSpace(cfg.PrinterName) && cfg.DeviceToken.Length >= 32)
                await StartAgentAsync();
        };
        FormClosing += (_, _) => { _agent?.Dispose(); };
    }

    private static void ConfigureWindowsStartup(bool enabled)
    {
        using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run", writable: true)
            ?? Registry.CurrentUser.CreateSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run", writable: true);
        if (enabled) key.SetValue("SaborDoChefCentral", "\"" + Application.ExecutablePath + "\"");
        else key.DeleteValue("SaborDoChefCentral", throwOnMissingValue: false);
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
                Directory.CreateDirectory(Path.GetDirectoryName(_configPath)!);
                File.WriteAllText(_configPath, JsonSerializer.Serialize(new PrinterConfig(), new JsonSerializerOptions { WriteIndented = true }));
                _status.Text = "Configuração inicial criada. Escolha a impressora e salve.";
                return;
            }
            var cfg = ReadConfigFile();
            if (!string.IsNullOrWhiteSpace(cfg.PrinterName) && _printers.Items.Contains(cfg.PrinterName)) _printers.SelectedItem = cfg.PrinterName;
            _token.Text = cfg.DeviceToken;
            _autoStart.Checked = cfg.AutoStartWithWindows;
            _status.Text = _configWarning ?? "Configuração carregada. Faça o teste USB antes de conectar.";
        }
        catch (Exception ex) { _status.Text = "Não foi possível ler a configuração: " + ex.Message; }
    }

    // Lê JSON UTF-8 e também arquivos UTF-16 antigos (inclusive sem BOM),
    // que podem começar com bytes 0x00 quando interpretados como UTF-8.
    private PrinterConfig ReadConfigFile()
    {
        var bytes = File.ReadAllBytes(_configPath);
        string json;
        if (bytes.Length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE)
            json = System.Text.Encoding.Unicode.GetString(bytes, 2, bytes.Length - 2);
        else if (bytes.Length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF)
            json = System.Text.Encoding.BigEndianUnicode.GetString(bytes, 2, bytes.Length - 2);
        else if (bytes.Length >= 2 && bytes.Where((value, index) => index % 2 == 1 && value == 0).Count() > bytes.Length / 8)
            json = System.Text.Encoding.Unicode.GetString(bytes);
        else
            json = System.Text.Encoding.UTF8.GetString(bytes);

        if (string.IsNullOrWhiteSpace(json)) return new PrinterConfig();
        try
        {
            return JsonSerializer.Deserialize<PrinterConfig>(json) ?? new PrinterConfig();
        }
        catch (JsonException)
        {
            // Preserve the original file (it may contain the device token) before
            // falling back to defaults, so the user can recover it if needed.
            var backup = _configPath + ".invalid-" + DateTime.Now.ToString("yyyyMMdd-HHmmss-fff");
            File.Copy(_configPath, backup, overwrite: false);
            _configWarning = "A configuração antiga estava inválida. Uma cópia foi preservada em: " + backup + ". Se necessário, informe novamente o token.";
            return new PrinterConfig();
        }
    }

    private PrinterConfig CurrentConfig()
    {
        var cfg = File.Exists(_configPath) ? ReadConfigFile() : new PrinterConfig();
        cfg.PrinterName = _printers.SelectedItem?.ToString() ?? "";
        cfg.DeviceToken = _token.Text.Trim();
        cfg.AutoStartWithWindows = _autoStart.Checked;
        return cfg;
    }

    private void SaveConfig()
    {
        if (_printers.SelectedItem is null) { _status.Text = "Instale ou selecione a impressora no Windows primeiro."; return; }
        try
        {
            var cfg = CurrentConfig();
            Directory.CreateDirectory(Path.GetDirectoryName(_configPath)!);
            File.WriteAllText(_configPath, JsonSerializer.Serialize(cfg, new JsonSerializerOptions { WriteIndented = true }), new System.Text.UTF8Encoding(encoderShouldEmitUTF8Identifier: false));
            ConfigureWindowsStartup(cfg.AutoStartWithWindows);
            _status.Text = cfg.AutoStartWithWindows ? "Configuração salva. Inicialização e conexão automáticas ativadas." : "Configuração salva nesta pasta. Inicialização automática desativada.";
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
        _agent.StatusChanged += status =>
        {
            if (IsHandleCreated && !IsDisposed)
                BeginInvoke(new Action(() => _status.Text = status));
        };
        _start.Enabled = false;
        _status.Text = "Aplicativo iniciado. Conectando ao Sabor do Chef automaticamente…";
        _agentTask = Task.Run(() => _agent.RunAsync());
        await Task.CompletedTask;
    }
}
