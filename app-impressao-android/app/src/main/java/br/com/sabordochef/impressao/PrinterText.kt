package br.com.sabordochef.impressao

import java.nio.charset.Charset

/**
 * Codificação ESC/POS para impressoras térmicas configuradas com a página PC860
 * (português). Usa Windows-1252 como alternativa caso IBM860 não esteja disponível.
 */
object PrinterText {
    private val encoding = try {
        Charset.forName("IBM860") to 3.toByte()
    } catch (_: Exception) {
        Charset.forName("windows-1252") to 16.toByte()
    }
    private val printerCharset: Charset = encoding.first
    private val codePage: Byte = encoding.second

    fun initialize(): ByteArray = byteArrayOf(
        0x1B, 0x40,
        0x1B, 0x74, codePage
    )

    fun encode(value: String): ByteArray = value.toByteArray(printerCharset)

    // Fonte B em altura dupla: um pouco menor que a fonte A ampliada,
    // mantendo boa leitura nas comandas de delivery, retirada e salão.
    fun encodeKitchen(value: String): ByteArray {
        val out = java.io.ByteArrayOutputStream()
        out.write(byteArrayOf(0x1B, 0x4D, 0x01, 0x1D, 0x21, 0x01))
        out.write(encode(value))
        out.write(byteArrayOf(0x1D, 0x21, 0x00, 0x1B, 0x4D, 0x00))
        return out.toByteArray()
    }
}
