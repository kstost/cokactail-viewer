/// Injected before the host loads its modules. Observe the actual input channel
/// and its video receiver without replacing the browser's PeerConnection class.
enum StreamMonitor {
    static let script = #"""
    (() => {
      const handler = window.webkit?.messageHandlers?.trvStats;
      const proto = window.RTCPeerConnection?.prototype;
      if (!handler || !proto) return;
      const log = line => { try { handler.postMessage({ line }); } catch {} };
      const fmt = (n, scale = 1) => Number.isFinite(n) ? Math.round(n * scale) / scale : '-';
      const delta = (a, b) => Number.isFinite(a) && Number.isFinite(b) && a >= b ? a - b : null;
      let active = null, serial = 0, lastTick = performance.now();

      // TailRTC's optional playout-delay extension (min=0, max<=350 ms)
      // lets libwebrtc switch to immediate rendering when the page resets
      // jitterBufferTarget. WebKit's prerender queue rejects timestamp zero
      // after a positive render timestamp. Decline just this extension in
      // the copy sent to TailRTC, keeping localDescription and codecs intact.
      const delayLine = /^a=extmap:\d+(?:\/[a-z]+)?[ \t]+http:\/\/www\.webrtc\.org\/experiments\/rtp-hdrext\/playout-delay(?:[ \t][^\r\n]*)?(?:\r?\n|$)/im;
      function withoutVideoDelay(sdp) {
        return sdp.split(/(?=^m=)/m).map(section => {
          if (!section.startsWith('m=video ')) return section;
          return section.replace(delayLine, '');
        }).join('');
      }
      const fetch = window.fetch;
      if (fetch) window.fetch = function (url, options) {
        const isOffer = typeof url === 'string' && (url === '/api/offer' ||
          /^\/api\/sessions\/[^/]+\/audio$/.test(url));
        if (isOffer && options?.method === 'POST' && typeof options.body === 'string') {
          try {
            const offer = JSON.parse(options.body);
            const sdp = withoutVideoDelay(offer.sdp);
            const removed = sdp !== offer.sdp;
            if (removed) options = {...options, body: JSON.stringify({...offer, sdp})};
            log('offer kind=' + (url === '/api/offer' ? 'initial' : 'audio') +
                ' playoutDelay=' + (removed ? 'removed' : 'absent'));
          } catch { log('offer unchanged: unreadable options'); }
        }
        return fetch.call(window, url, options);
      };

      // Record activity only, never the key, pointer coordinates or clipboard payload.
      function input(event) {
        const stage = document.getElementById('stage');
        if (active && stage?.contains(event.target)) active.inputAt = performance.now();
      }
      for (const name of ['keydown', 'pointerdown', 'wheel']) {
        window.addEventListener(name, input, {capture: true, passive: true});
      }

      function reset(s, why) {
        if (s.gap) s.log('reset reason=' + why + ' gap=' + s.gap);
        s.prev = null;
        s.gap = '';
        s.inputAt = -Infinity;
        s.epoch++;
      }
      function unwatch(s) {
        if (s.callback != null) s.el.cancelVideoFrameCallback?.(s.callback);
        s.callback = null;
        s.events?.abort();
        s.events = null;
        s.el = s.stream = s.track = null;
      }
      function watch(s, el, stream, track) {
        unwatch(s);
        reset(s, 'track-change');
        s.el = el;
        s.stream = stream;
        s.track = track;
        s.started = false;
        s.clockMoved = false;
        s.nextPlay = 0;
        s.nextKey = 0;
        if (!track) return;
        const events = s.events = new AbortController();
        const observe = event => {
          s.log('event=' + event.type + ' ready=' + el.readyState + ' paused=' + el.paused +
                ' mutedTrack=' + track.muted + ' state=' + track.readyState);
        };
        for (const name of ['playing', 'waiting', 'stalled', 'pause', 'emptied', 'error', 'resize']) {
          el.addEventListener(name, observe, {signal: events.signal});
        }
        for (const name of ['mute', 'unmute', 'ended']) {
          track.addEventListener(name, observe, {signal: events.signal});
        }
        watchFrames(s);
        s.log('attached rvfc=' + (s.callback != null) + ' audioTracks=' + stream.getAudioTracks().length);
      }

      function watchFrames(s) {
        const {el, events} = s;
        if (s.callback != null) el.cancelVideoFrameCallback?.(s.callback);
        s.frames = s.lastFrame = s.callback = s.mediaTime = s.rtp = null;
        // rVFC signals submission for composition, not physical display. Keep
        // missing counters unknown, including before the first callback.
        if (typeof el.requestVideoFrameCallback === 'function') {
          const onFrame = (time, meta) => {
            if (s.events !== events) return;
            s.lastFrame = time;
            s.mediaTime = meta.mediaTime;
            s.rtp = meta.rtpTimestamp;
            s.frames = meta.presentedFrames > 0 ? meta.presentedFrames : (s.frames ?? 0) + 1;
            s.callback = el.requestVideoFrameCallback(onFrame);
          };
          s.callback = el.requestVideoFrameCallback(onFrame);
        }
      }

      function valid(s) {
        return active === s && s.pc.connectionState === 'connected' && !document.hidden &&
          s.track?.readyState === 'live' && s.el.srcObject === s.stream &&
          s.stream.getVideoTracks()[0] === s.track && document.getElementById('screen') === s.el &&
          document.getElementById('connection')?.hidden === true;
      }

      function keyframe(s, now, reason) {
        if (now < s.nextKey) return;
        if (s.channel.readyState !== 'open' || s.channel.bufferedAmount > 65536) {
          s.log('keyframe deferred input=' + s.channel.readyState + ' buffered=' + s.channel.bufferedAmount);
          return;
        }
        s.nextKey = now + 5000;
        try {
          s.channel.send('request-keyframe');
          s.log('ACTION request-keyframe reason=' + reason);
        } catch (e) { s.log('keyframe error=' + e.name); }
      }

      // Never clear or replace #screen.srcObject. WebKit may stay at
      // HAVE_NOTHING for seconds after detaching a live stream.
      function resumePaused(s, now) {
        if (!s.el.paused || now < s.nextPlay) return;
        s.nextPlay = now + 5000;
        s.log('ACTION play reason=' + s.gap);
        s.el.play().catch(e => s.log('play error=' + e.name));
      }

      function check(s, now, prev, dd, df, db, dp) {
        const recentInput = s.inputAt > now - 3500;
        let gap = '';
        if (s.el.currentTime > prev.clock) s.clockMoved = true;
        if (s.el.paused) gap = 'PAUSED';
        else if (dp > 0) gap = ''; // Buffered frames are still being presented.
        else if (dd > 0 && dp === 0) gap = 'PRESENT-GAP';
        else if (dd > 0 && s.frames == null && s.clockMoved && s.el.currentTime === prev.clock) gap = 'CLOCK-GAP';
        else if (dd === 0 && df > 0) gap = 'DECODE-GAP';
        else if (dd === 0 && db > 0) gap = 'FRAME-GAP';
        else if (dd === 0 && db === 0 && recentInput) gap = 'NO-MEDIA';

        if (!gap) {
          if (s.gap && (dp > 0 || (s.callback == null && dd > 0))) {
            s.log('RESUMED after=' + s.gap + ' ms=' + Math.round(now - s.since) +
                  ' evidence=' + (dp > 0 ? 'presentation' : 'decode'));
            s.gap = '';
          } else if (s.gap && db === 0 && !recentInput) {
            s.log('quiet after=' + s.gap + ' recovery=unconfirmed');
            s.gap = '';
          }
          return;
        }
        if (gap !== s.gap) {
          s.gap = gap;
          s.since = prev.time;
          s.log('GAP ' + gap + ' recentInput=' + recentInput);
        }
        if (now - s.since < 1500 || !valid(s)) return;
        if (gap === 'PAUSED') {
          resumePaused(s, now);
        } else if (gap !== 'PRESENT-GAP' && gap !== 'CLOCK-GAP') {
          // A presentation gap with advancing decode is not a missing keyframe.
          keyframe(s, now, gap);
        }
      }

      function sample(s, report) {
        const now = performance.now();
        const {pc, channel, el, track} = s;
        let v, pair, audio;
        report.forEach(r => {
          if (r.type === 'inbound-rtp' && (r.kind || r.mediaType) === 'video' &&
              (!r.trackIdentifier || r.trackIdentifier === track.id)) v = r;
          if (r.type === 'inbound-rtp' && (r.kind || r.mediaType) === 'audio') audio = r;
          if (r.type === 'candidate-pair' && r.state === 'succeeded' && (r.nominated || r.selected)) pair = r;
        });
        if (!v) {
          s.log('no inbound video stats');
          reset(s, 'no-stats');
          return;
        }
        const prev = s.prev;
        if (prev && prev.id === v.id && v.timestamp <= prev.stamp) {
          s.log('stale stats ageMs=' + fmt(now - prev.time));
          return;
        }
        const current = {id:v.id, stamp:v.timestamp, time:now, d:v.framesDecoded,
                         f:v.framesReceived, b:v.bytesReceived, p:s.frames, clock:el.currentTime};
        const dt = now - prev?.time;
        const dd = delta(current.d, prev?.d), df = delta(current.f, prev?.f);
        const db = delta(current.b, prev?.b), dp = delta(current.p, prev?.p);
        const rate = n => n == null ? '-' : fmt(n * 1000 / dt, 10);
        const candidate = id => report.get(id)?.candidateType || '?';
        const quality = el.getVideoPlaybackQuality?.();
        const receiver = pc.getReceivers().find(r => r.track === track);
        const target = receiver?.jitterBufferTarget;
        const targetMs = target === null ? 'auto' : fmt(target);
        const answer = pc.remoteDescription?.sdp;
        if (answer !== s.answer || targetMs !== s.targetMs) {
          s.answer = answer;
          s.targetMs = targetMs;
          s.log('timing playoutDelay=' + (!answer ? 'unknown' : delayLine.test(answer) ? 'negotiated' : 'off') +
                ' jitterTargetMs=' + targetMs);
        }
        s.log(pc.connectionState + ' ice=' + pc.iceConnectionState + ' input=' + channel.readyState +
          ' buffered=' + channel.bufferedAmount + ' recentInput=' + (now - s.inputAt < 3500) +
          ' codec=' + (report.get(v.codecId)?.mimeType || '?') + ' size=' + el.videoWidth + 'x' + el.videoHeight +
          ' jitterTargetMs=' + targetMs + ' dtMs=' + fmt(dt) + ' fps=' + rate(dd) + ' shown=' + rate(dp) +
          ' bytes=' + fmt(current.b) + ' deltaBytes=' + fmt(db) + ' received=' + fmt(current.f) +
          ' decoded=' + fmt(current.d) + ' keyframes=' + fmt(v.keyFramesDecoded) +
          ' dropped=' + fmt(v.framesDropped) + ' presented=' + fmt(s.frames) +
          ' frameAgeMs=' + (s.lastFrame == null ? '-' : fmt(now - s.lastFrame)) +
          ' playerFrames=' + fmt(quality?.totalVideoFrames) + ' playerDrops=' + fmt(quality?.droppedVideoFrames) +
          ' rendered=' + fmt(v.framesRendered) + ' emitted=' + fmt(v.jitterBufferEmittedCount) +
          ' audioEmitted=' + fmt(audio?.jitterBufferEmittedCount) + ' audioSamples=' + fmt(audio?.totalSamplesReceived) +
          ' frameTime=' + fmt(s.mediaTime,1000) + ' frameRtp=' + fmt(s.rtp) +
          ' clock=' + fmt(el.currentTime,1000) + ' ready=' + el.readyState + ' paused=' + el.paused +
          ' trackMuted=' + track.muted + ' audioMuted=' + el.muted +
          ' freezes=' + fmt(v.freezeCount) + '/' + fmt(v.totalFreezesDuration,100) + 's' +
          ' lost=' + fmt(v.packetsLost) + ' jitter=' + fmt(v.jitter,1000) +
          ' nack=' + fmt(v.nackCount) + ' pli=' + fmt(v.pliCount) + ' fir=' + fmt(v.firCount) +
          ' rtt=' + fmt(pair?.currentRoundTripTime,1000) +
          ' path=' + (pair ? candidate(pair.localCandidateId) + '>' + candidate(pair.remoteCandidateId) : '-') +
          ' hidden=' + document.hidden + ' focus=' + document.hasFocus());
        if (!s.started && el.readyState >= 2 && el.videoWidth && !el.paused) s.started = true;
        if (s.started && prev && prev.id === v.id && dt < 2500 && valid(s)) {
          check(s, now, prev, dd, df, db, dp);
          if (dd > 0) s.inputAt = -Infinity;
        } else if (s.gap) reset(s, 'baseline');
        s.prev = current;
      }

      async function tick(s) {
        const now = performance.now();
        if (now - lastTick > 2500) s.log('timer gapMs=' + fmt(now - lastTick));
        lastTick = now;
        if (s.pc.connectionState !== 'connected' || document.hidden) return;
        const el = document.getElementById('screen');
        const stream = el?.srcObject;
        const track = stream?.getVideoTracks?.()[0];
        if (track !== s.track || stream !== s.stream || el !== s.el) {
          if (track && !s.pc.getReceivers().some(r => r.track === track)) {
            if (!s.waitingForReceiver) s.log('waiting for matching video receiver');
            s.waitingForReceiver = true;
            return;
          }
          s.waitingForReceiver = false;
          watch(s, el, stream, track);
        }
        if (!valid(s)) {
          if (s.prev) reset(s, 'inactive');
          return;
        }
        if (s.pending && now - s.pending.time < 3000) return;
        if (s.pending) s.log('stats timeout');
        const pending = s.pending = {time: now, epoch: s.epoch};
        try {
          const report = await s.pc.getStats();
          if (s.pending === pending && s.epoch === pending.epoch && valid(s)) sample(s, report);
        } finally {
          if (s.pending === pending) s.pending = null;
        }
      }

      // If the compositor stops updating after rVFC, the page counters can
      // still look healthy. Let the user mark that instant and refresh video.
      window.addEventListener('trv-refresh-video', () => {
        const s = active;
        if (!s || !valid(s)) { log('manual refresh skipped: no active video'); return; }
        const now = performance.now();
        s.log('manual refresh previousGap=' + (s.gap || 'none'));
        s.gap = 'MANUAL';
        s.since = now;
        resumePaused(s, now);
        keyframe(s, now, 'MANUAL');
      });

      const create = proto.createDataChannel;
      proto.createDataChannel = function (...args) {
        const channel = create.apply(this, args);
        if (channel.label !== 'input') return channel;
        if (active) unwatch(active);
        const id = ++serial;
        const s = active = {pc:this, channel, epoch:0, log:line => log('pc' + id + ' ' + line)};
        reset(s, 'open');
        s.log('monitor started');
        this.addEventListener('connectionstatechange', () => {
          if (active !== s) return;
          s.log('state=' + this.connectionState + ' ice=' + this.iceConnectionState);
          reset(s, 'connection');
        });
        return channel;
      };
      // Only intervene if a returning window still has no fresh frame.
      function resumeVisibleVideo() {
        const s = active;
        if (!s || !valid(s)) return;
        const now = performance.now();
        if (s.el.paused) resumePaused(s, now);
        if (s.lastFrame != null && now - s.lastFrame > 1500) keyframe(s, now, 'VISIBLE');
      }
      window.addEventListener('focus', resumeVisibleVideo);
      document.addEventListener('visibilitychange', () => {
        if (!active) return;
        active.log('visibility=' + document.visibilityState);
        reset(active, 'visibility');
        if (!document.hidden) resumeVisibleVideo();
      });
      setInterval(() => {
        // No connection to watch: keep the clock current, so the first tick of the next
        // connection does not report the wait as a timer delay.
        if (!active) { lastTick = performance.now(); return; }
        if (active.pc.connectionState === 'closed') {
          active.log('closed');
          unwatch(active);
          active = null;
          return;
        }
        tick(active).catch(e => log('monitor error=' + e.name));
      }, 1000);
      log('monitor ready intervalMs=1000 policy=no-rtp-playout-delay keepSource=true');
    })();
    """#
}
