#ifndef OPENSSLFOLDERS_H
#define OPENSSLFOLDERS_H

// CoCo: where OpenSSL looks for its settings and modules on Windows.

#include <QtGlobal>

#ifdef Q_OS_WIN

    #include <cstdlib>
    #include <string>

    #include <Windows.h>

namespace opensslFolders
{
    // The folder of the running program, without a slash at the end. It needs no QCoreApplication.
    inline std::wstring programFolder()
    {
        std::wstring path(32768, L'\0');
        path.resize(GetModuleFileNameW(nullptr, path.data(), static_cast<DWORD>(path.size())));
        const auto end = path.find_last_of(L'\\');
        // The caller must never end up in the root of a drive.
        return end == std::wstring::npos ? std::wstring(L"?") : path.substr(0, end);
    }

    // OpenSSL has fixed folders from the machine that built it. This names one in the installation folder instead; it is
    // not there, and OpenSSL goes on without.
    // Call it first in main(). The programs that this one starts inherit it.
    inline void setProtected()
    {
        const std::wstring folder = programFolder() + L"\\openssl";
        _wputenv_s(L"OPENSSL_CONF", (folder + L"\\openssl.cnf").c_str());
        _wputenv_s(L"OPENSSL_MODULES", folder.c_str());
        _wputenv_s(L"OPENSSL_ENGINES", folder.c_str());
    }
}

#endif

#endif // OPENSSLFOLDERS_H
