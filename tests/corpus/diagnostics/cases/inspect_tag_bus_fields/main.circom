pragma circom 2.2.3;
bus Point() {
    signal {inner} x;
    signal y;
}
template T() {
    input Point() p;
    signal input b;
    signal output o;
    signal unused;
    o <== p.x * p.y + b;
}
template Main() {
    signal input x;
    signal output o;
    Point() q;
    q.x.inner = 9;
    q.x <== x;
    q.y <== x;
    component c = T();
    c.p <== q;
    c.b <== x;
    o <== c.o;
}
component main = Main();
