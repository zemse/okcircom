pragma circom 2.2.0;
template A() {
    signal input {a} i;
    signal output {b} o;
    o <== i;
}
template T() {
    signal input x;
    component c = A();
    c.o.b = 2;
    c.i.a = 3;
    var k = c.i.a;
    c.i <== x;
}
component main = T();
