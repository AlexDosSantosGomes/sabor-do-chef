# Sabor do Chef — Central de Impressão Windows

Aplicativo gráfico de teste para Windows 10/11 e impressora térmica USB instalada no Windows.

## Como usar
1. Extraia todo o ZIP para uma pasta do computador.
2. Abra **SaborDoChef.WindowsPrinter.exe**. A janela do aplicativo deve permanecer aberta.
3. Escolha a impressora térmica na lista.
4. Clique em **Salvar configuração**.
5. Marque **Iniciar com o Windows e conectar automaticamente** (opção ativada por padrão) e clique em **Salvar configuração**.
6. Clique em **Imprimir teste USB** e confirme que saiu papel.
7. Faça o pareamento no painel administrativo e cole o token do dispositivo. Depois de salvar, a central passa a iniciar com o Windows e conectar automaticamente.

O arquivo de configuração é salvo em `%LOCALAPPDATA%\\SaborDoChef\\printer-config.json`. Não abra esse arquivo pelo navegador; as configurações são feitas na própria janela do aplicativo. Não compartilhe esse arquivo porque ele pode conter o token do dispositivo.

## Recursos
- Interface gráfica com seleção das impressoras instaladas no Windows.
- Salvamento local da impressora e do token.
- Teste de impressão USB sem conexão com a fila.
- Inicialização automática com o Windows e conexão automática quando impressora e token já estiverem configurados.
- Conexão à fila usando a Edge Function existente e Supabase Realtime.
- Modelos para delivery (duas vias), retirada, salão, fechamento de comanda e fechamento diário.\n- Observações por prato no padrão do APK: texto em maiúsculas e negrito, com o rótulo `(Obs.: ...)`.\n- Fonte térmica ampliada na mesma escala ESC/POS do APK, sem ampliar a largura da bobina.
- Confirmação pendente persistida localmente.

## Segurança e custos
Não contém service_role, não altera tabelas, não cria migrations e não agenda consultas. Enquanto Realtime estiver conectado, não consulta a fila periodicamente. A central acessa a fila somente depois de estar configurada com token e impressora. Não ative simultaneamente com a central Android.

## Limitações do teste
O sucesso da compilação não garante compatibilidade física. É necessário testar impressão, acentuação, corte e os comprovantes reais antes de usar na operação. A compilação precisa ser seguida de teste físico da impressora, acentuação, corte e comprovantes antes de ativar em produção.
