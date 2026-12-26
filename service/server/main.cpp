#include <QDir>

#include "version.h"
#include "localserver.h"
#include "logger.h"
#include "systemservice.h"
#include "opensslFolders.h"
#include "core/utils/utilities.h"

#ifdef Q_OS_WIN
#include "platforms/windows/daemon/protectedfolder.h"
#include "platforms/windows/daemon/windowsdaemontunnel.h"

namespace {
int s_argc = 0;
char** s_argv = nullptr;
}  // namespace

#endif

int runApplication(int argc, char** argv)
{
    QCoreApplication app(argc,argv);

#ifdef Q_OS_WIN
    if(argc > 2){
        s_argc = argc;
        s_argv = argv;
        QStringList tokens;
        for (int i = 1; i < argc; ++i) {
            tokens.append(QString(argv[i]));
        }

        if (!tokens.empty() && tokens[0] == "tunneldaemon") {
            // This process belongs to one tunnel and ends with it.
            WindowsDaemonTunnel daemon;
            return daemon.run(tokens);
        }
    }
#endif

    LocalServer localServer;
    return app.exec();

}


int main(int argc, char **argv)
{
#ifdef Q_OS_WIN
    opensslFolders::setProtected();
    // Gives the folder its rights, before anything is written there.
    if (!ProtectedFolder::prepareLogFolder(Logger::systemLogDir())) {
        Logger::disableServiceLog();
    }
#else
    Utils::initializePath(Logger::systemLogDir());
#endif
    Logger::removeOldLog(true);

    if (argc >= 2) {
        qInfo() << "Started as console application";
        return runApplication(argc, argv);
    }
    else {
        qInfo() << "Started as system service";
#ifdef Q_OS_WIN
        ProtectedFolder::repairInstallationFolder();
        ProtectedFolder::removePrivateFiles();
        SystemService systemService(argc, argv);
        return systemService.exec();
#else
    return runApplication(argc, argv);
#endif

    }
}
