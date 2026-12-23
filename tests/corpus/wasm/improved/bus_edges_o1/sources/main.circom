pragma circom 2.2.3;

// Zero-length bus fields, a whole-bus `<--` followed by `===`, and logged fields.
bus V(n) {
    signal v[n];
}

bus W(n) {
    V(n) inner;
    signal tail;
}

template BusEdges() {
    V(0) input none;
    W(0) input w0;
    W(2) input w;
    W(2) output copy;
    W(2) weak;
    signal output o;
    weak <-- w;
    weak === w;
    copy <== weak;
    log(copy.inner.v[1], w0.tail);
    o <== copy.tail * w0.tail;
}

component main = BusEdges();
