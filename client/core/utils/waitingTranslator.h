#ifndef WAITINGTRANSLATOR_H
#define WAITINGTRANSLATOR_H

#include <QMutex>
#include <QTranslator>

// CoCo: since Qt 6.10 QTranslator::translate() finds nothing while another thread translates at the same moment, so a
// message could appear in English in the Persian app. This one waits for its turn. load() stays outside the lock,
// because Qt itself may translate from inside it.
class WaitingTranslator : public QTranslator
{
public:
    using QTranslator::QTranslator;

    QString translate(const char *context, const char *sourceText, const char *disambiguation = nullptr, int n = -1) const override
    {
        QMutexLocker locker(&m_mutex);
        return QTranslator::translate(context, sourceText, disambiguation, n);
    }

private:
    mutable QMutex m_mutex;
};

#endif // WAITINGTRANSLATOR_H
