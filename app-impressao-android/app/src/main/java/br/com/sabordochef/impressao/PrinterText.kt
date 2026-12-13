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

    // Mantém a fonte A ampliada que estava sendo usada antes do último ajuste.
    private const val ITEM_NOTE_START = "\u0001"
    private const val ITEM_NOTE_END = "\u0002"

    fun itemNote(value: String): String = ITEM_NOTE_START + value + ITEM_NOTE_END

    fun encodeKitchen(value: String): ByteArray {
        val out = java.io.ByteArrayOutputStream()
        out.write(byteArrayOf(0x1D, 0x21, 0x01))
        var position = 0
        while (position < value.length) {
            val start = value.indexOf(ITEM_NOTE_START, position)
            if (start < 0) {
                out.write(encode(value.substring(position)))
                break
            }
            out.write(encode(value.substring(position, start)))
            val contentStart = start + ITEM_NOTE_START.length
            val end = value.indexOf(ITEM_NOTE_END, contentStart)
            if (end < 0) {
                out.write(encode(value.substring(start)))
                break
            }
            out.write(byteArrayOf(0x1B, 0x45, 0x01))
            out.write(encode(value.substring(contentStart, end).uppercase(java.util.Locale("pt", "BR"))))
            out.write(byteArrayOf(0x1B, 0x45, 0x00))
            position = end + ITEM_NOTE_END.length
        }
        out.write(byteArrayOf(0x1D, 0x21, 0x00))
        out.write(byteArrayOf(0x1B, 0x45, 0x00))
        return out.toByteArray()
    }
}
