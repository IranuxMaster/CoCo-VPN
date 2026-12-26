#include "retryFor.h"

RetryFor::RetryFor(int totalMsec, int pauseMsec, QObject *parent) : QObject(parent), m_totalMsec(totalMsec), m_timer(this)
{
    m_timer.setSingleShot(true);
    m_timer.setInterval(pauseMsec);
    connect(&m_timer, &QTimer::timeout, this, &RetryFor::tryOnce);
}

void RetryFor::start(const std::function<bool()> &step, const std::function<void(bool isDone)> &end)
{
    stop();
    m_step = step;
    m_end = end;
    m_clock.start();
    tryOnce();
}

void RetryFor::stop()
{
    ++m_number;
    m_timer.stop();
}

bool RetryFor::isWaiting() const
{
    return m_timer.isActive();
}

void RetryFor::tryOnce()
{
    const int number = m_number;
    const auto step = m_step;
    const bool isDone = step();
    if (number != m_number) {
        return; // the step can run the event loop, and it was stopped there
    }
    if (!isDone && m_clock.elapsed() < m_totalMsec) {
        m_timer.start();
        return;
    }
    const auto end = m_end;
    stop();
    end(isDone);
}
