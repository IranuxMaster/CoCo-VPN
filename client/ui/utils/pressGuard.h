#ifndef PRESSGUARD_H
#define PRESSGUARD_H

#include <QElapsedTimer>
#include <QObject>

// Lets only the first press of a double click through. A press within ignoredMsec of the last accepted one is ignored,
// every later one is accepted, whatever state the app is in.
//
// The time of a press is the one the system gave to the mouse, touch or key event, not the moment the app got to it: on a
// slow computer both can lie far apart. A press without such an event (a gamepad, a screen reader), or whose event
// has no time, counts from now.
class PressGuard : public QObject
{
    Q_OBJECT

public:
    static constexpr int ignoredMsec = 500;

    // inputSource sends the events to look at: the application.
    explicit PressGuard(QObject *inputSource, QObject *parent = nullptr);

    // Call it while the press is being handled.
    bool accept();

    bool eventFilter(QObject *watched, QEvent *event) override;

private:
    struct Time
    {
        bool isKnown = false;
        quint64 msec = 0;
    };

    // The event being handled right now. Its clock can be compared only with itself.
    Time m_input;
    int m_inputNumber = 0;

    bool m_hasAccepted = false;
    Time m_acceptedInput;
    QElapsedTimer m_sinceAccepted;
};

#endif // PRESSGUARD_H
