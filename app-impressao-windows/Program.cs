using System.Text;
using System.Windows.Forms;
using SaborDoChef.WindowsPrinter;

Encoding.RegisterProvider(CodePagesEncodingProvider.Instance);
ApplicationConfiguration.Initialize();
Application.Run(new MainForm());
