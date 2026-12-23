## Decide on the transfer worker so a busy window cannot delay an automatic pause.
import cps/bittorrent/[client, pieces]

proc finishedDownload*(tc: TorrentClient, event: ClientEventKind): bool =
  ## React only to newly downloaded pieces. A disk scan or an explicit
  ## resume of previously complete data must still allow sharing.
  case event
  of cekCompleted:
    result = tc.state == csSeeding
  of cekPieceVerified:
    # Full torrents have a subsequent cekCompleted event. Let it run so
    # the client records completion and notifies its trackers.
    when declared(wantedComplete):
      result = tc.state == csDownloading and tc.pieceMgr != nil and
        not tc.pieceMgr.isComplete and tc.wantedComplete
  else:
    discard
