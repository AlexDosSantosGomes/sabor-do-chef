# Sabor do Chef — Central de impressão Windows

Primeira versão de desenvolvimento da central para Windows 10/11 e impressora USB instalada no Windows.

## Estado

- Cliente HTTP para a Edge Function existente `printer-device-api`.
- Listener Supabase Realtime no tópico já usado pelo Android (`realtime:printer-queue`).
- Sem consulta periódica à fila enquanto o Realtime está conectado; recuperação limitada a 15 segundos quando desconectado.
- Reserva, conclusão e falha usam as ações existentes da API.
- Persistência local de confirmação pendente para evitar reenviar uma impressão já entregue à impressora após queda de internet.
- Envio ESC/POS RAW pelo spooler do Windows.
- Modelos iniciais para delivery, retirada, salão, fechamento de comanda e fechamento diário.

**Ainda não é versão pronta para operação.** A formatação dos comprovantes precisa ser comparada linha a linha com a versão Android, e o corte automático/acentuação precisam ser validados fisicamente na Goldensky. Não ativar ao mesmo tempo que o Android.

## Configuração

1. Compilar em um computador Windows com .NET 8 SDK.
2. Executar uma vez para gerar `printer-config.json`.
3. No painel administrativo, parear um dispositivo com o nome **Central Windows** e copiar o token retornado uma única vez para `DeviceToken`.
4. Informar em `PrinterName` o nome exato exibido em Configurações > Impressoras e scanners.
5. Manter o Android desligado enquanto esta central estiver ativa.

O token é segredo local. Não compartilhar o arquivo `printer-config.json` nem colocá-lo no Git.

## Segurança e custo

O programa não contém chave service_role, não altera tabelas, não cria migrations, não agenda consultas e não faz polling quando o Realtime está saudável. O pareamento usa a API administrativa já existente.
