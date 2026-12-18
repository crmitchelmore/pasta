// The caller supplies either the authenticated Actions API client or a public fetch.
export async function readReleaseReference(getLatestRelease) {
  try {
    const release = await getLatestRelease();
    const version = String(release?.tag_name ?? '').replace(/^v/, '');
    if (release?.draft !== false || release?.prerelease !== false || !/^\d+\.\d+\.\d+$/.test(version)) {
      return { unavailable: 'invalid published-release metadata' };
    }
    return { version };
  } catch (error) {
    return { unavailable: Number.isInteger(error?.status) ? `HTTP ${error.status}` : 'request failed' };
  }
}
