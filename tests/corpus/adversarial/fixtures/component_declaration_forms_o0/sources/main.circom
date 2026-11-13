pragma circom 2.2.3;

// Components declared before, with and after instantiation, several per declaration.
template A() {
    signal input x;
    signal output y;
    y <== x * x;
}

template T() {
    signal input a;
    signal output o;
    component c1, c2 = A();
    component c3;
    c1 = A();
    c3 = A();
    c1.x <== a;
    c2.x <== c1.y;
    c3.x <== c2.y;
    o <== c3.y;
}

component main = T();
