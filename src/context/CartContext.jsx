import React, { createContext, useContext, useState, useEffect } from 'react';
import { useToast } from './ToastContext';
import { ALL_PRODUCTS, FEATURED_PRODUCTS } from '../utils/demoData';
import { isDemoMode } from './AuthContext';
import { productService } from '../services/productService';

const CartContext = createContext(null);
const STORAGE_KEY = 'navpc_campus_cart_items';

const UUID_REGEX = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
export const isUUID = (str) => typeof str === 'string' && UUID_REGEX.test(str);

const INITIAL_DEMO_ITEMS = [
  {
    product: FEATURED_PRODUCTS[0], // Casio Calculator (stock: 2)
    quantity: 1,
  },
  {
    product: FEATURED_PRODUCTS[1], // Campus Lanyard (stock: 15)
    quantity: 1,
  },
];

export function CartProvider({ children }) {
  const { showToast } = useToast();
  const [cartItems, setCartItems] = useState(() => {
    try {
      const saved = localStorage.getItem(STORAGE_KEY);
      if (saved) {
        const parsed = JSON.parse(saved);
        if (Array.isArray(parsed) && parsed.length > 0) {
          if (!isDemoMode) {
            // Live mode: filter strictly for valid UUID items, purge demo items
            const liveItems = parsed.filter(
              (item) => item?.product?.id && isUUID(item.product.id) && !item.product.isDemo
            );
            return liveItems;
          } else {
            // Demo mode: Re-validate against current demo catalog
            return parsed
              .map((item) => {
                const freshProduct = ALL_PRODUCTS.find((p) => p.id === item.product?.id) || item.product;
                return {
                  product: freshProduct,
                  quantity: Math.min(item.quantity, freshProduct.stock > 0 ? freshProduct.stock : 1),
                };
              })
              .filter((item) => item.product && item.product.stock > 0);
          }
        }
      }
    } catch (e) {
      console.warn('Failed to parse cart from storage:', e);
    }
    // Strict fallback:
    // Live mode: empty cart by default
    // Demo mode: sample items for demonstration
    return isDemoMode ? INITIAL_DEMO_ITEMS : [];
  });

  // Revalidate live cart items against real database products on mount
  useEffect(() => {
    if (isDemoMode || cartItems.length === 0) return;

    let mounted = true;
    async function revalidateLiveCart() {
      let needsUpdate = false;
      const revalidated = [];

      for (const item of cartItems) {
        if (!isUUID(item.product?.id)) {
          needsUpdate = true;
          continue; // discard non-UUID demo residue
        }

        try {
          const fresh = await productService.getProductById(item.product.id);
          if (fresh && fresh.stock > 0) {
            const clampedQty = Math.min(item.quantity, fresh.stock);
            if (
              clampedQty !== item.quantity ||
              fresh.price !== item.product.price ||
              fresh.stock !== item.product.stock
            ) {
              needsUpdate = true;
            }
            revalidated.push({
              product: fresh,
              quantity: clampedQty,
            });
          } else {
            // Product out of stock, deleted, or unlisted
            needsUpdate = true;
          }
        } catch (err) {
          console.warn('Cart revalidation error for product:', item.product?.id, err);
          revalidated.push(item);
        }
      }

      if (mounted && needsUpdate) {
        setCartItems(revalidated);
      }
    }

    revalidateLiveCart();

    return () => {
      mounted = false;
    };
  }, [isDemoMode]);

  useEffect(() => {
    try {
      localStorage.setItem(STORAGE_KEY, JSON.stringify(cartItems));
    } catch (e) {
      console.warn('Failed to save cart to storage:', e);
    }
  }, [cartItems]);

  const addToCart = (product, quantity = 1) => {
    if (!product) return false;

    // Reject non-UUID / demo products in live mode
    if (!isDemoMode && (!product.id || !isUUID(product.id))) {
      showToast('Cannot add demonstration item to live campus cart.', 'error');
      return false;
    }

    // 1. Stock validation
    if (product.stock <= 0) {
      showToast(`Cannot add "${product.title || 'Item'}": Currently out of stock.`, 'error');
      return false;
    }

    let addedSuccessfully = true;

    setCartItems((prevItems) => {
      const existingIndex = prevItems.findIndex((item) => item.product.id === product.id);

      if (existingIndex > -1) {
        const currentQty = prevItems[existingIndex].quantity;
        const requestedTotal = currentQty + quantity;

        if (requestedTotal > product.stock) {
          showToast(
            `Quantity adjusted to available stock limit (${product.stock} ${product.stock === 1 ? 'item' : 'items'}).`,
            'warning'
          );
          const updated = [...prevItems];
          updated[existingIndex].quantity = product.stock;
          return updated;
        }

        const updated = [...prevItems];
        updated[existingIndex].quantity = requestedTotal;
        showToast(`Updated "${product.title}" quantity to ${requestedTotal}!`, 'success');
        return updated;
      }

      // If new item
      const safeQty = Math.min(quantity, product.stock);
      if (quantity > product.stock) {
        showToast(
          `Added maximum available quantity (${product.stock} items) to cart.`,
          'warning'
        );
      } else {
        showToast(`Added "${product.title}" to campus cart!`, 'success');
      }

      return [...prevItems, { product, quantity: safeQty }];
    });

    return addedSuccessfully;
  };

  const removeFromCart = (productId) => {
    setCartItems((prev) => prev.filter((item) => item.product.id !== productId));
    showToast('Item removed from cart', 'info');
  };

  const updateQuantity = (productId, newQuantity) => {
    const item = cartItems.find((i) => i.product.id === productId);
    if (!item) return;

    if (newQuantity <= 0) {
      removeFromCart(productId);
      return;
    }

    if (newQuantity > item.product.stock) {
      showToast(
        `Cannot exceed available stock limit (${item.product.stock} ${item.product.stock === 1 ? 'item' : 'items'}).`,
        'warning'
      );
      setCartItems((prev) =>
        prev.map((i) =>
          i.product.id === productId ? { ...i, quantity: item.product.stock } : i
        )
      );
      return;
    }

    setCartItems((prev) =>
      prev.map((i) =>
        i.product.id === productId ? { ...i, quantity: newQuantity } : i
      )
    );
  };

  const clearCart = () => {
    setCartItems([]);
    showToast('Campus cart cleared', 'info');
  };

  const totalItems = cartItems.reduce((sum, item) => sum + item.quantity, 0);
  const subtotal = cartItems.reduce(
    (sum, item) => sum + item.product.price * item.quantity,
    0
  );

  return (
    <CartContext.Provider
      value={{
        cartItems,
        totalItems,
        subtotal,
        addToCart,
        removeFromCart,
        updateQuantity,
        clearCart,
      }}
    >
      {children}
    </CartContext.Provider>
  );
}

export function useCart() {
  const context = useContext(CartContext);
  if (!context) {
    throw new Error('useCart must be used within a CartProvider');
  }
  return context;
}
