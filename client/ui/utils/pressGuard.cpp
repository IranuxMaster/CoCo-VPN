#include "pressGuard.h"

#include <QEvent>
#include <QInputEvent>

PressGuard::PressGuard(QObject *inputSource, QObject *parent) : QObject(parent)
{
    inputSource->installEventFilter(this);
}

bool PressGuard::eventFilter(QObject *watched, QEvent *event)
{
    switch (event->type()) {
    case QEvent::MouseButtonPress:
    case QEvent::MouseButtonDblClick:
    case QEvent::MouseButtonRelease:
    case QEvent::TouchBegin:
    case QEvent::TouchEnd:
    case QEvent::KeyPress:
    case QEvent::KeyRelease: {
        // 0 means that the event carries no time.
        const quint64 msec = static_cast<QInputEvent *>(event)->timestamp();
        m_input = { msec != 0, msec };
        // Forgotten as soon as the event has been handled.
        const int number = ++m_inputNumber;
        QMetaObject::invokeMethod(
                this,
                [this, number]() {
                    if (number == m_inputNumber) {
                        m_input = {};
                    }
                },
                Qt::QueuedConnection);
        break;
    }
    default:
        break;
    }
    return QObject::eventFilter(watched, event);
}

bool PressGuard::accept()
{
    if (m_hasAccepted) {
        const bool isSameClock = m_input.isKnown && m_acceptedInput.isKnown;
        // Unsigned: a clock that started over gives a large number, so the press is accepted.
        const quint64 passed = isSameClock ? m_input.msec - m_acceptedInput.msec : static_cast<quint64>(m_sinceAccepted.elapsed());
        if (passed < ignoredMsec) {
            return false;
        }
    }

    m_hasAccepted = true;
    m_acceptedInput = m_input;
    m_sinceAccepted.start();
    return true;
}
