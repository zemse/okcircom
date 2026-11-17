pragma circom 2.2.3;
bus Point() {
    signal {inner} x;
    signal y;
}
template T(n) {
    input Point() {outer, big} p;
    signal output o;
    signal unused;
    o <== p.x * p.y;
}
template Main() {
    signal input x;
    signal output o;
    Point() {outer, big} q;
    q.outer = 4;
    q.x.inner = 9;
    q.x <== x;
    q.y <== x;
    component c = T(3);
    c.p <== q;
    o <== c.o;
}
component main = Main();
