pragma circom 2.2.0;
bus B() {
    signal {t} a;
}
template T() {
    signal input x;
    B() p;
    var k = p.a.u;
    var j = p.b;
    p.a <== x;
}
component main = T();
