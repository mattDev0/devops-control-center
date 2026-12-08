import { useState, useEffect } from 'react';

const MIN_RETRY_MS = 2000;
const MAX_RETRY_MS = 30000;
// A stream that stayed open this long was healthy, so the next drop retries fast.
const HEALTHY_STREAM_MS = 30000;

// Helper to read SSE streams using fetch and custom Authorization headers
async function readSseStream(url, token, onMessage, onError, signal) {
  let retryDelay = MIN_RETRY_MS;
  while (!signal.aborted) {
    const openedAt = Date.now();
    try {
      const response = await fetch(url, {
        headers: {
          'Authorization': `Bearer ${token}`
        },
        signal
      });

      // An expired or non-admin session will not fix itself by retrying.
      if (response.status === 401 || response.status === 403) {
        const authError = new Error(`HTTP error! Status: ${response.status}`);
        authError.fatal = true;
        onError(authError);
        return;
      }

      if (!response.ok) {
        throw new Error(`HTTP error! Status: ${response.status}`);
      }

      const reader = response.body.getReader();
      const decoder = new TextDecoder('utf-8');
      let buffer = '';

      while (!signal.aborted) {
        const { value, done } = await reader.read();
        if (done) break;

        buffer += decoder.decode(value, { stream: true });
        const lines = buffer.split('\n');
        buffer = lines.pop(); // save incomplete line

        for (const line of lines) {
          if (signal.aborted) break;
          const trimmed = line.trim();
          if (trimmed.startsWith('data:')) {
            const data = trimmed.slice(5).trim();
            onMessage(data);
          }
        }
      }
    } catch (err) {
      if (signal.aborted) return;
      onError(err);
    }
    // Wait before reconnecting if we haven't been aborted. Streams that keep
    // closing straight away back off exponentially instead of reconnecting
    // every two seconds forever.
    if (!signal.aborted) {
      if (Date.now() - openedAt >= HEALTHY_STREAM_MS) {
        retryDelay = MIN_RETRY_MS;
      }
      await new Promise(resolve => setTimeout(resolve, retryDelay));
      retryDelay = Math.min(retryDelay * 2, MAX_RETRY_MS);
    }
  }
}

export function useSystemLogs(token) {
  const [logs, setLogs] = useState([]);

  useEffect(() => {
    if (!token) {
      setLogs([]);
      return;
    }

    const controller = new AbortController();
    
    readSseStream(
      'api/servers/logs',
      token,
      (data) => {
        setLogs((prevLogs) => {
          const newLogs = [...prevLogs, data];
          return newLogs.slice(-50);
        });
      },
      (err) => {
        console.error("System logs SSE connection lost. Reconnecting...", err);
      },
      controller.signal
    );

    return () => {
      controller.abort();
    };
  }, [token]);

  return logs;
}

export function useDeploymentLogs(token, activeLogDeployment, showLogsModal) {
  const [activeDeploymentLogs, setActiveDeploymentLogs] = useState([]);

  useEffect(() => {
    if (!showLogsModal || !activeLogDeployment || !token) {
      setActiveDeploymentLogs([]);
      return;
    }

    setActiveDeploymentLogs([]);
    const controller = new AbortController();

    readSseStream(
      `api/servers/logs?id=${encodeURIComponent(activeLogDeployment.id)}`,
      token,
      (data) => {
        setActiveDeploymentLogs((prevLogs) => {
          const newLogs = [...prevLogs, data];
          return newLogs.slice(-150); // limit to 150 lines
        });
      },
      (err) => {
        console.error("Deployment log stream error:", err);
        setActiveDeploymentLogs((prevLogs) => [
          ...prevLogs,
          err.fatal ? "⚠️ Log access needs an admin session." : "⚠️ Log stream disconnected. Retrying...",
        ]);
      },
      controller.signal
    );

    return () => {
      controller.abort();
    };
  }, [showLogsModal, activeLogDeployment, token]);

  return activeDeploymentLogs;
}

export function useDockerContainerLogs(token, activeLogContainer, showLogsModal) {
  const [activeContainerLogs, setActiveContainerLogs] = useState([]);

  useEffect(() => {
    if (!showLogsModal || !activeLogContainer || !token) {
      setActiveContainerLogs([]);
      return;
    }

    setActiveContainerLogs([]);
    const controller = new AbortController();

    readSseStream(
      `api/servers/docker/containers/${encodeURIComponent(activeLogContainer.id)}/logs`,
      token,
      (data) => {
        setActiveContainerLogs((prevLogs) => {
          const newLogs = [...prevLogs, data];
          return newLogs.slice(-150); // limit to 150 lines
        });
      },
      (err) => {
        console.error("Docker container log stream error:", err);
        setActiveContainerLogs((prevLogs) => [
          ...prevLogs,
          err.fatal ? "⚠️ Log access needs an admin session." : "⚠️ Log stream disconnected. Retrying...",
        ]);
      },
      controller.signal
    );

    return () => {
      controller.abort();
    };
  }, [showLogsModal, activeLogContainer, token]);

  return activeContainerLogs;
}
