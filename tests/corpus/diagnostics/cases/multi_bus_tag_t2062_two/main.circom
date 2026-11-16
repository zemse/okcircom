pragma circom 2.2.0;
bus B() {
    signal {t} a;
}
template T() {
    signal input x;
    B() p;
    p.a.t = x;
    p.a.t = x + 1;
    p.a <== x;
}
component main = T();
