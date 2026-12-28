// Safari may use the hardware rate. Keep mic and playback aligned at 16 kHz.
class ConversationMic extends AudioWorkletProcessor {
  constructor(options) {
    super(); this.duplex = !!options.processorOptions?.duplex;
    this.gain = 16;
    this.chunk = new Int16Array(this.duplex ? 2560 : 1280); this.used = this.phase = this.sum = this.renderSum = this.n = 0;
    this.port.onmessage = ({data: muted}) => {
      if (muted === null) { this.closed = true; return; }
      this.muted = muted;
      if (muted) this.used = this.phase = this.sum = this.renderSum = this.n = 0;
    };
  }
  process(inputs) {
    if (this.closed) { this.port.postMessage(null); return false; }
    if (this.muted) return true;
    const mic = inputs[0][0] || [], render = inputs[1]?.[0];
    for (let i=0;i<mic.length;i++) {
      this.sum += mic[i]; this.renderSum += render?.[i] || 0; this.n++; this.phase += 16000;
      if (this.phase < sampleRate) continue;
      const value = Math.round(32767 * Math.max(-1, Math.min(1, this.sum / this.n)));
      const reference = Math.round(32767 * Math.max(-1, Math.min(1, this.renderSum / this.n)));
      this.sum = this.renderSum = this.n = 0;
      do {
        this.phase -= sampleRate;
        this.chunk[this.used++] = value;
        if(this.duplex)this.chunk[this.used++] = reference;
        if (this.used === this.chunk.length) {
          // Quiet phone input can fall below speech detection. Limit each complete
          // packet before it leaves the worklet, preserving the playback reference.
          const stride = this.duplex ? 2 : 1;
          let peak = 0;
          for (let j=0; j<this.used; j+=stride) peak = Math.max(peak, Math.abs(this.chunk[j]));
          this.gain = Math.max(1, Math.min(16, this.gain * 1.15, 24576 / peak));
          for (let j=0; j<this.used; j+=stride) this.chunk[j] = Math.round(this.chunk[j] * this.gain);
          this.port.postMessage(this.chunk.buffer, [this.chunk.buffer]);
          this.chunk = new Int16Array(this.duplex ? 2560 : 1280); this.used = 0;
        }
      } while (this.phase >= sampleRate);
    }
    return true;
  }
}
registerProcessor('conversation-mic', ConversationMic);
