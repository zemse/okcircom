pragma circom 2.2.0;
bus B() {
    signal {t} a;
}
template T() {
    signal input x;
    B() p;
    q.a.t = 1;
    r.a <== x;
    p.a <== x;
}
component main = T();
