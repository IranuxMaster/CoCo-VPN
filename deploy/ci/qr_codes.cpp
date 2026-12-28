// Writes QR codes made with the app's own generator, for qr_codes_test.py. The keys and addresses in them are made up.
// Build: g++ -std=c++17 -I client/3rd/qrcodegen deploy/ci/qr_codes.cpp client/3rd/qrcodegen/qrcodegen.cpp
// One code per line: name, text in hex, modules per side, the modules row by row (1 is dark); separated by tabs.
#include <cstdint>
#include <cstdio>
#include <string>

#include "qrcodegen.hpp"

static std::uint32_t state = 1984;

static unsigned char nextByte()
{
    state = state * 1103515245u + 12345u;
    return static_cast<unsigned char>(state >> 16);
}

static std::string base64Url(const std::string &data)
{
    static const char alphabet[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    std::string text;
    for (std::size_t i = 0; i < data.size(); i += 3) {
        std::uint32_t bits = 0;
        for (std::size_t j = 0; j < 3; ++j)
            bits = bits << 8 | (i + j < data.size() ? static_cast<unsigned char>(data[i + j]) : 0);
        for (std::size_t j = 0; j < 4 && i + j <= data.size(); ++j)
            text += alphabet[bits >> (18 - 6 * j) & 63];
    }
    return text;
}

static void write(const char *name, const std::string &text)
{
    const qrcodegen::QrCode code = qrcodegen::QrCode::encodeText(text.c_str(), qrcodegen::QrCode::Ecc::LOW);
    std::printf("%s\t", name);
    for (unsigned char byte : text)
        std::printf("%02x", byte);
    std::printf("\t%d\t", code.getSize());
    for (int y = 0; y < code.getSize(); ++y)
        for (int x = 0; x < code.getSize(); ++x)
            std::putchar(code.getModule(x, y) ? '1' : '0');
    std::putchar('\n');
}

int main()
{
    // As qrCodeUtils::generateQrCodeImageSeries does it: 1984, number of codes, place, length, then 850 bytes of the data
    for (unsigned char place = 0; place < 3; ++place) {
        const int length = place < 2 ? 850 : 310;
        std::string part = { '\x07', '\xc0', '\x03', static_cast<char>(place), 0, 0,
                             static_cast<char>(length >> 8), static_cast<char>(length & 255) };
        for (int i = 0; i < length; ++i)
            part += static_cast<char>(nextByte());
        write(("series " + std::to_string(place + 1)).c_str(), base64Url(part));
    }

    // As qrCodeUtils::generatePlainQrCodeImage does it: the whole file in one code
    std::string file = "[Interface]\nAddress = 10.8.1.2/32\nDNS = 1.1.1.1\nPrivateKey = not-a-key\n\n[Peer]\nEndpoint = 192.0.2.1:51820\n";
    write("WireGuard file", file);
    write("Persian name", "{\"description\":\"سرور خانه\"}");
    file += "I1 = <b 0x";
    while (file.size() < 1500)
        file += "0123456789abcdef"[nextByte() & 15];
    write("long AmneziaWG file", file + ">\n");
    while (file.size() < 2900)
        file += "0123456789abcdef"[nextByte() & 15];
    write("longest AmneziaWG file", file + ">\n");
}
