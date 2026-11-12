pragma circom 2.2.3;

// Partially created component arrays, created out of order: subcomponents sort by name, then by numeric
// index vector (c[2] before c[10] and c[11], unlike their strings), which fixes wire order and .sym names.
template Square(k) {
    signal input x;
    signal output y;
    y <== x * x + k;
}

template ComponentArrayOrder() {
    signal input a[12];
    signal output o;
    component c[12];
    component d[2][11];
    c[10] = Square(1);
    c[2] = Square(2);
    c[11] = Square(1);
    d[1][10] = Square(3);
    d[1][2] = Square(3);
    d[0][10] = Square(2);
    c[10].x <== a[10];
    c[2].x <== a[2];
    c[11].x <== a[11];
    d[1][10].x <== a[1];
    d[1][2].x <== a[0];
    d[0][10].x <== a[3];
    o <== c[10].y + c[2].y + c[11].y + d[1][10].y + d[1][2].y + d[0][10].y;
}

component main = ComponentArrayOrder();
