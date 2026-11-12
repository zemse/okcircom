pragma circom 2.2.3;

// Multiple substitutions of array elements and whole arrays (B17, B19).

template Pair() {
    signal input b;
    signal input a;
    signal output hi;
    signal output lo;
    hi <== a * b;
    lo <== a - b;
}
template T() {
    signal input a[2];
    signal output o[2];
    signal output p[2];
    (o[0], o[1]) <== Pair()(a[0], a[1]);
    (p, _) <== (a, o);
}

component main = T();
