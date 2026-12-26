export interface ClosableHttpServer {
  close(callback: (error?: Error) => void): void;
  closeIdleConnections?(): void;
  closeAllConnections?(): void;
}

function isClosableServerList(
  value: ClosableHttpServer | readonly ClosableHttpServer[],
): value is readonly ClosableHttpServer[] {
  return Array.isArray(value);
}

export async function shutdownHttpServer(
  httpServers: ClosableHttpServer | readonly ClosableHttpServer[],
  closeApplication: () => Promise<void>,
): Promise<void> {
  const servers: readonly ClosableHttpServer[] = isClosableServerList(httpServers)
    ? httpServers
    : [httpServers];

  const httpClosed = Promise.all(
    servers.map(
      (httpServer) =>
        new Promise<void>((resolve, reject) => {
          httpServer.close((error) => {
            if (error) reject(error);
            else resolve();
          });
        }),
    ),
  );

  for (const httpServer of servers) {
    httpServer.closeIdleConnections?.();
  }

  await closeApplication();

  for (const httpServer of servers) {
    httpServer.closeIdleConnections?.();
    httpServer.closeAllConnections?.();
  }

  await httpClosed;
}
