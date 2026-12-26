#ifndef RETRYFOR_H
#define RETRYFOR_H

#include <QElapsedTimer>
#include <QObject>
#include <QTimer>

#include <functional>

// CoCo: a step that can fail for a moment, such as finding the address of a network adapter that was just set up. It is
// tried at once and then again until it works or the time is over.
class RetryFor : public QObject
{
    Q_OBJECT

public:
    RetryFor(int totalMsec, int pauseMsec, QObject *parent = nullptr);

    // Ends an earlier try. "end" is called once with the result, or never after stop().
    void start(const std::function<bool()> &step, const std::function<void(bool isDone)> &end);
    void stop();
    bool isWaiting() const;

private:
    void tryOnce();

    const int m_totalMsec;
    QTimer m_timer;
    QElapsedTimer m_clock;
    std::function<bool()> m_step;
    std::function<void(bool)> m_end;
    int m_number = 0; // changes with every start and stop
};

#endif // RETRYFOR_H
