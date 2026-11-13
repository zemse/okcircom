pragma circom 2.2.3;

// A bus array assigned to a single bus (T2061).
bus P() {
    signal x;
    signal y;
}

bus Q() {
    signal x;
    signal y;
}

bus V(n) {
    signal v[n];
}

template RejectBusDimensions() {
    P input p[2];
    P output q;
    q <== p;
}

component main = RejectBusDimensions();
